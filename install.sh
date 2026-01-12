#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

auto_detect_container_environment
trap handle_install_interrupt INT TERM

if [[ "$IN_CONTAINER" == "true" ]]; then
  print_error "This installer must be run on a Proxmox VE host, not inside a container (CTID=${DETECTED_CTID:-unknown})."
  exit 1
fi

need pct
need pvesh
need sed
need awk
need tr
need timeout

if [[ "${EUID}" -ne 0 ]]; then
  die "Run as root."
fi

# ----------------------------
# Defaults
# ----------------------------
DEFAULT_OS_TEMPLATE="local:vztmpl/ubuntu-22.04-standard_22.04-1_amd64.tar.zst"
DEFAULT_BRIDGE="vmbr0"
DEFAULT_STORAGE="local-lvm"
DEFAULT_CORES="2"
DEFAULT_MEM="4096"      # MB
DEFAULT_DISK="30"       # GB

DEFAULT_DHIS2_MAJOR="42"
DEFAULT_TOMCAT_PORT="8080"
DEFAULT_TOMCAT_VERSION="10.1.26"

DHIS2_HOME_DEFAULT="/opt/dhis2"
DHIS2_CONFIG_DIR_DEFAULT="/etc/dhis2"
TOMCAT_BASE_DEFAULT="/opt/tomcat"
TOMCAT_USER_DEFAULT="tomcat"
TOMCAT_GROUP_DEFAULT="tomcat"
TOMCAT_SERVICE_DEFAULT="tomcat"

TEMPLATES="$SCRIPT_DIR/templates"

# ----------------------------
# Template rendering
# ----------------------------
_escape_sed() {
  # escape for sed replacement
  echo "$1" | sed -e 's/[\/&]/\\&/g'
}

render_template() {
  # render_template <template_path>
  local tpl="$1"
  [[ -f "$tpl" ]] || die "Template not found: $tpl"
  local out
  out="$(cat "$tpl")"

  # Replace {{VARS}} that we use
  out="$(echo "$out" | sed \
    -e "s/{{DB_NAME}}/$(_escape_sed "${DB_NAME:-}")/g" \
    -e "s/{{DB_USER}}/$(_escape_sed "${DB_USER:-}")/g" \
    -e "s/{{DB_PASS}}/$(_escape_sed "${DB_PASS:-}")/g" \
    -e "s/{{SERVER_BASE_URL_LINE}}/$(_escape_sed "${SERVER_BASE_URL_LINE:-}")/g" \
    -e "s/{{DHIS2_HOME}}/$(_escape_sed "${DHIS2_HOME:-}")/g" \
    -e "s/{{TOMCAT_USER}}/$(_escape_sed "${TOMCAT_USER:-}")/g" \
    -e "s/{{TOMCAT_GROUP}}/$(_escape_sed "${TOMCAT_GROUP:-}")/g" \
    -e "s/{{TOMCAT_BASE}}/$(_escape_sed "${TOMCAT_BASE:-}")/g" \
    -e "s/{{INSTANCE_NAME}}/$(_escape_sed "${INSTANCE_NAME:-}")/g" \
    -e "s/{{NGINX_BASE_URL}}/$(_escape_sed "${NGINX_BASE_URL:-}")/g" \
    -e "s/{{NGINX_PATH}}/$(_escape_sed "${NGINX_PATH:-}")/g" \
    -e "s/{{DHIS2_IP}}/$(_escape_sed "${DHIS2_IP:-}")/g" \
    -e "s/{{TOMCAT_HTTP_PORT}}/$(_escape_sed "${TOMCAT_HTTP_PORT:-}")/g" \
    -e "s/{{NGINX_SERVER_NAME}}/$(_escape_sed "${NGINX_SERVER_NAME:-_}")/g" \
  )"
  echo "$out"
}

# ----------------------------
# Proxmox LXC create helpers
# ----------------------------
create_lxc() {
  local node="$1" ctid="$2" hostname="$3" template="$4"
  local storage="$5" disk_gb="$6" cores="$7" mem_mb="$8"
  local bridge="$9" ipcidr="${10}" gw="${11}" dns="${12}" rootpass="${13}"

  print_info "Creating LXC ${ctid} on node ${node} (${hostname})..."
  CURRENT_INSTALL_CTID="$ctid"
  CONTAINER_CREATED_FOR_CLEANUP="true"

  pct create "$ctid" "$template" \
    --hostname "$hostname" \
    --rootfs "${storage}:${disk_gb}" \
    --cores "$cores" \
    --memory "$mem_mb" \
    --net0 "name=eth0,bridge=${bridge},ip=${ipcidr},gw=${gw}" \
    --nameserver "$dns" \
    --password "$rootpass" \
    --features "nesting=1,keyctl=1" \
    --unprivileged 1

  pct start "$ctid"
  print_ok "LXC ${ctid} created and started."
}

# ----------------------------
# Collect input
# ----------------------------
print_info "Proxmox nodes available:"
pvesh get /nodes --output-format=yaml 2>/dev/null | sed -n 's/^node: //p' || true

PVE_NODE="$(prompt 'Target Proxmox node name (e.g., pve01)' '')"

CTID="$(prompt 'DHIS2 LXC CTID (e.g., 201)' '')"
CT_HOSTNAME="$(prompt 'DHIS2 LXC hostname (e.g., dhis2-prod)' '')"
CT_HOSTNAME_SLUG="$(slugify "$CT_HOSTNAME")"

INSTANCE_NAME="$CT_HOSTNAME_SLUG"

DEFAULT_DB_NAME="$CT_HOSTNAME_SLUG"
DEFAULT_DB_USER="$CT_HOSTNAME_SLUG"
DEFAULT_NGX_PATH="/$CT_HOSTNAME_SLUG"

OS_TEMPLATE="$(prompt 'Ubuntu template volume (pve template) for DHIS2 LXC' "$DEFAULT_OS_TEMPLATE")"
STORAGE="$(prompt 'Proxmox storage for rootfs' "$DEFAULT_STORAGE")"
BRIDGE="$(prompt 'Bridge to attach LXC (e.g., vmbr0)' "$DEFAULT_BRIDGE")"
CORES="$(prompt 'CPU cores' "$DEFAULT_CORES")"
MEM="$(prompt 'Memory (MB)' "$DEFAULT_MEM")"
DISK="$(prompt 'Disk size (GB)' "$DEFAULT_DISK")"

CT_IP_CIDR="$(prompt 'DHIS2 LXC IPv4 CIDR (e.g., 10.10.10.50/24)' '')"
CT_GW="$(prompt 'DHIS2 LXC gateway (e.g., 10.10.10.1)' '')"
CT_DNS="$(prompt 'DHIS2 LXC DNS server' '1.1.1.1')"

CT_ROOT_PASS="$(prompt 'DHIS2 LXC root password (blank = auto-generate)' '')"
if [[ -z "$CT_ROOT_PASS" ]]; then
  CT_ROOT_PASS="$(random_password)"
  print_ok "Generated root password for DHIS2 LXC."
fi

DHIS2_MAJOR="$(prompt 'DHIS2 major release channel' "$DEFAULT_DHIS2_MAJOR")"
DHIS2_WAR_URL_DEFAULT="https://releases.dhis2.org/${DHIS2_MAJOR}/dhis2-stable-latest.war"
DHIS2_WAR_URL="$(prompt 'DHIS2 WAR URL' "$DHIS2_WAR_URL_DEFAULT")"

DB_NAME="$(prompt 'PostgreSQL DB name (default from hostname)' "$DEFAULT_DB_NAME")"
DB_USER="$(prompt 'PostgreSQL username (default from hostname)' "$DEFAULT_DB_USER")"
DB_PASS="$(prompt 'PostgreSQL password (blank = auto-generate)' '')"
if [[ -z "$DB_PASS" ]]; then
  DB_PASS="$(random_password)"
  print_ok "Generated DB password."
fi

# DHIS2/Tomcat config defaults
DHIS2_HOME="$(prompt 'DHIS2 home directory (inside container)' "$DHIS2_HOME_DEFAULT")"
DHIS2_CONFIG_DIR="$(prompt 'DHIS2 config directory (inside container)' "$DHIS2_CONFIG_DIR_DEFAULT")"
TOMCAT_VERSION="$(prompt 'Tomcat version' "$DEFAULT_TOMCAT_VERSION")"
TOMCAT_HTTP_PORT="$(prompt 'Tomcat HTTP port' "$DEFAULT_TOMCAT_PORT")"
TOMCAT_BASE="$(prompt 'Tomcat base directory (inside container)' "$TOMCAT_BASE_DEFAULT")"
TOMCAT_USER="$(prompt 'Tomcat user' "$TOMCAT_USER_DEFAULT")"
TOMCAT_GROUP="$(prompt 'Tomcat group' "$TOMCAT_GROUP_DEFAULT")"
TOMCAT_SERVICE="$(prompt 'Tomcat systemd service name' "$TOMCAT_SERVICE_DEFAULT")"

# NGINX is hosted on ANOTHER container (as requested)
ENABLE_NGINX="$(prompt 'Configure NGINX reverse proxy on a SEPARATE LXC? (yes/no)' 'no')"
ENABLE_NGINX="$(echo "$ENABLE_NGINX" | tr '[:upper:]' '[:lower:]')"

NGINX_CTID=""
NGINX_HOSTNAME=""
NGINX_IP_CIDR=""
NGINX_GW=""
NGINX_DNS=""
NGINX_ROOT_PASS=""
NGINX_VHOST_FILE=""
NGINX_BASE_URL=""
NGINX_PATH="$DEFAULT_NGX_PATH"
NGINX_SERVER_NAME="_"

SERVER_BASE_URL_LINE=""

if [[ "$ENABLE_NGINX" == "yes" ]]; then
  NGINX_CTID="$(prompt 'NGINX LXC CTID (e.g., 202)' '')"
  NGINX_HOSTNAME="$(prompt 'NGINX LXC hostname' "nginx-$CT_HOSTNAME_SLUG")"
  NGINX_IP_CIDR="$(prompt 'NGINX LXC IPv4 CIDR (e.g., 10.10.10.60/24)' '')"
  NGINX_GW="$(prompt 'NGINX LXC gateway' "$CT_GW")"
  NGINX_DNS="$(prompt 'NGINX LXC DNS server' "$CT_DNS")"
  NGINX_ROOT_PASS="$(prompt 'NGINX LXC root password (blank = auto-generate)' '')"
  if [[ -z "$NGINX_ROOT_PASS" ]]; then
    NGINX_ROOT_PASS="$(random_password)"
    print_ok "Generated root password for NGINX LXC."
  fi

  NGINX_PATH="$(prompt 'NGINX path (e.g., /dhis2 or /'"$CT_HOSTNAME_SLUG"')' "$NGINX_PATH")"
  # normalize: ensure starts with / and no trailing /
  [[ "$NGINX_PATH" =~ ^/ ]] || NGINX_PATH="/$NGINX_PATH"
  NGINX_PATH="$(echo "$NGINX_PATH" | sed -E 's:/*$::')"
  [[ -n "$NGINX_PATH" ]] || NGINX_PATH="/$CT_HOSTNAME_SLUG"

  NGINX_BASE_URL="$(prompt 'Base URL (e.g., https://dhis2.moh.gov.zm'"$NGINX_PATH"')' '')"
  [[ -n "$NGINX_BASE_URL" ]] || die "Base URL is required when NGINX is enabled."

  NGINX_VHOST_FILE="$(prompt 'NGINX vhost file name under /etc/nginx/sites-available (e.g., dhis2.moh.gov.zm.conf)' 'dhis2.moh.gov.zm.conf')"
  NGINX_SERVER_NAME="$(prompt 'NGINX server_name (for minimal vhost creation fallback)' '_' )"

  SERVER_BASE_URL_LINE="server.base.url = $NGINX_BASE_URL"
fi

# ----------------------------
# Create DHIS2 LXC (if missing)
# ----------------------------
if pct status "$CTID" >/dev/null 2>&1; then
  print_warn "DHIS2 CTID $CTID already exists, skipping create."
else
  create_lxc "$PVE_NODE" "$CTID" "$CT_HOSTNAME" "$OS_TEMPLATE" "$STORAGE" "$DISK" "$CORES" "$MEM" "$BRIDGE" "$CT_IP_CIDR" "$CT_GW" "$CT_DNS" "$CT_ROOT_PASS"
fi
CONTAINER_CREATED_FOR_CLEANUP="false"

# ----------------------------
# Create NGINX LXC (if enabled and missing)
# ----------------------------
if [[ "$ENABLE_NGINX" == "yes" ]]; then
  if pct status "$NGINX_CTID" >/dev/null 2>&1; then
    print_warn "NGINX CTID $NGINX_CTID already exists, skipping create."
  else
    # lightweight defaults for nginx container
    create_lxc "$PVE_NODE" "$NGINX_CTID" "$NGINX_HOSTNAME" "$OS_TEMPLATE" "$STORAGE" "10" "1" "1024" "$BRIDGE" "$NGINX_IP_CIDR" "$NGINX_GW" "$NGINX_DNS" "$NGINX_ROOT_PASS"
  fi
  CONTAINER_CREATED_FOR_CLEANUP="false"
fi

# ----------------------------
# Install DHIS2 inside DHIS2 LXC
# ----------------------------
DHIS2_IP="$(echo "$CT_IP_CIDR" | cut -d/ -f1)"

DHIS_CONF_CONTENT="$(render_template "$TEMPLATES/dhis/dhis.conf.tpl")"
TOMCAT_SERVICE_CONTENT="$(render_template "$TEMPLATES/tomcat/tomcat.service.tpl")"
SETENV_CONTENT="$(render_template "$TEMPLATES/tomcat/setenv.sh.tpl")"

print_info "Generating in-container installer (DHIS2)..."
INSIDE_INSTALL="$(mktemp)"
cat > "$INSIDE_INSTALL" <<EOS
#!/usr/bin/env bash
set -euo pipefail

# Minimal logging
BLUE='\\033[0;34m'; GREEN='\\033[0;32m'; YELLOW='\\033[1;33m'; RED='\\033[0;31m'; NC='\\033[0m'
print_info(){ echo -e "\${BLUE}[INFO]\${NC} \$*"; }
print_ok(){ echo -e "\${GREEN}[ OK ]\${NC} \$*"; }
print_warn(){ echo -e "\${YELLOW}[WARN]\${NC} \$*"; }
print_error(){ echo -e "\${RED}[ERR ]\${NC} \$*" >&2; }

safe_systemctl() {
  local action="\$1"; shift
  timeout 5 systemctl "\$action" "\$@" 2>/dev/null || {
    if [[ "\$action" == "daemon-reload" ]]; then
      return 0
    elif [[ "\$action" == "start" || "\$action" == "enable" ]]; then
      print_info "Note: systemctl \$action failed (may be in unprivileged container)"
      return 1
    else
      return 1
    fi
  }
}

DHIS2_HOME='${DHIS2_HOME}'
DHIS2_CONFIG_DIR='${DHIS2_CONFIG_DIR}'
DHIS2_WAR_URL='${DHIS2_WAR_URL}'
DB_NAME='${DB_NAME}'
DB_USER='${DB_USER}'
DB_PASS='${DB_PASS}'

TOMCAT_VERSION='${TOMCAT_VERSION}'
TOMCAT_HTTP_PORT='${TOMCAT_HTTP_PORT}'
TOMCAT_BASE='${TOMCAT_BASE}'
TOMCAT_USER='${TOMCAT_USER}'
TOMCAT_GROUP='${TOMCAT_GROUP}'
TOMCAT_SERVICE='${TOMCAT_SERVICE}'

print_info "Installing dependencies..."
apt-get update -y
DEBIAN_FRONTEND=noninteractive apt-get install -y \\
  ca-certificates curl gnupg unzip tar gzip \\
  openjdk-17-jdk \\
  postgresql postgresql-contrib postgis postgresql-postgis \\
  libpostgresql-jdbc-java

# tomcat user/group
if ! id -u "\${TOMCAT_USER}" >/dev/null 2>&1; then
  groupadd --system "\${TOMCAT_GROUP}"
  useradd --system --gid "\${TOMCAT_GROUP}" --home "\${TOMCAT_BASE}" --shell /usr/sbin/nologin "\${TOMCAT_USER}"
fi

mkdir -p "\${TOMCAT_BASE}"
TOMCAT_TGZ="/tmp/apache-tomcat-\${TOMCAT_VERSION}.tar.gz"
TOMCAT_URL="https://archive.apache.org/dist/tomcat/tomcat-10/v\${TOMCAT_VERSION}/bin/apache-tomcat-\${TOMCAT_VERSION}.tar.gz"

if [[ ! -d "\${TOMCAT_BASE}/apache-tomcat-\${TOMCAT_VERSION}" ]]; then
  print_info "Downloading Tomcat \${TOMCAT_VERSION}..."
  curl -fsSL "\${TOMCAT_URL}" -o "\${TOMCAT_TGZ}"
  tar -xzf "\${TOMCAT_TGZ}" -C "\${TOMCAT_BASE}"
  rm -f "\${TOMCAT_TGZ}"
fi

ln -sfn "\${TOMCAT_BASE}/apache-tomcat-\${TOMCAT_VERSION}" "\${TOMCAT_BASE}/current"
chown -R "\${TOMCAT_USER}:\${TOMCAT_GROUP}" "\${TOMCAT_BASE}/apache-tomcat-\${TOMCAT_VERSION}"

# set tomcat port (first connector)
SERVER_XML="\${TOMCAT_BASE}/current/conf/server.xml"
sed -i "0,/Connector port=\\"[0-9]\\\\+\\"/s//Connector port=\\"\${TOMCAT_HTTP_PORT}\\"/" "\${SERVER_XML}" || true

# JDBC jar into tomcat lib
JDBC_JAR=""
if [[ -f /usr/share/java/postgresql.jar ]]; then
  JDBC_JAR=/usr/share/java/postgresql.jar
else
  JDBC_JAR=\$(ls -1 /usr/share/java/postgresql*.jar 2>/dev/null | head -n1 || true)
fi
if [[ -z "\${JDBC_JAR}" || ! -f "\${JDBC_JAR}" ]]; then
  print_error "PostgreSQL JDBC jar not found."
  exit 1
fi
cp -f "\${JDBC_JAR}" "\${TOMCAT_BASE}/current/lib/"
chown "\${TOMCAT_USER}:\${TOMCAT_GROUP}" "\${TOMCAT_BASE}/current/lib/\$(basename "\${JDBC_JAR}")"

# DHIS2 config
mkdir -p "\${DHIS2_HOME}" "\${DHIS2_CONFIG_DIR}"
cat > "\${DHIS2_CONFIG_DIR}/dhis.conf" <<'DHISCONF'
${DHIS_CONF_CONTENT}
DHISCONF
chmod 0640 "\${DHIS2_CONFIG_DIR}/dhis.conf"
chown root:"\${TOMCAT_GROUP}" "\${DHIS2_CONFIG_DIR}/dhis.conf"

# link into dhis2.home
if [[ ! -e "\${DHIS2_HOME}/dhis.conf" ]]; then
  ln -s "\${DHIS2_CONFIG_DIR}/dhis.conf" "\${DHIS2_HOME}/dhis.conf"
fi

# setenv.sh
cat > "\${TOMCAT_BASE}/current/bin/setenv.sh" <<'SETENV'
${SETENV_CONTENT}
SETENV
chmod +x "\${TOMCAT_BASE}/current/bin/setenv.sh"
chown "\${TOMCAT_USER}:\${TOMCAT_GROUP}" "\${TOMCAT_BASE}/current/bin/setenv.sh"

# PostgreSQL init
print_info "Configuring PostgreSQL db/user/extensions..."
safe_systemctl enable --now postgresql || true

if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='\${DB_USER}'" | grep -q 1; then
  sudo -u postgres psql -c "CREATE USER \${DB_USER} WITH PASSWORD '\${DB_PASS}';"
fi
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='\${DB_NAME}'" | grep -q 1; then
  sudo -u postgres psql -c "CREATE DATABASE \${DB_NAME} OWNER \${DB_USER};"
fi

sudo -u postgres psql -d "\${DB_NAME}" -c "CREATE EXTENSION IF NOT EXISTS postgis;" >/dev/null 2>&1 || true
sudo -u postgres psql -d "\${DB_NAME}" -c "CREATE EXTENSION IF NOT EXISTS btree_gist;" >/dev/null 2>&1 || true

# Deploy WAR
WEBAPPS="\${TOMCAT_BASE}/current/webapps"
rm -rf "\${WEBAPPS}/ROOT" "\${WEBAPPS}/ROOT.war" || true

print_info "Downloading DHIS2 WAR..."
curl -fL "\${DHIS2_WAR_URL}" -o "\${WEBAPPS}/ROOT.war"
chown "\${TOMCAT_USER}:\${TOMCAT_GROUP}" "\${WEBAPPS}/ROOT.war"

# systemd service
cat > "/etc/systemd/system/\${TOMCAT_SERVICE}.service" <<'TOMCATSVC'
${TOMCAT_SERVICE_CONTENT}
TOMCATSVC

safe_systemctl daemon-reload || true
safe_systemctl enable "\${TOMCAT_SERVICE}" || true
safe_systemctl start "\${TOMCAT_SERVICE}" || true

print_ok "DHIS2 deployed. Tomcat port: \${TOMCAT_HTTP_PORT}"
EOS

chmod +x "$INSIDE_INSTALL"

print_info "Pushing and executing DHIS2 installer in CT ${CTID}..."
pct push "$CTID" "$INSIDE_INSTALL" /root/dhis2-install.sh -p
pct exec "$CTID" -- bash -lc "bash /root/dhis2-install.sh"
rm -f "$INSIDE_INSTALL"

print_ok "DHIS2 installed in CT ${CTID} (http://${DHIS2_IP}:${TOMCAT_HTTP_PORT}/)"

# ----------------------------
# Configure NGINX in separate container (optional)
# ----------------------------
if [[ "$ENABLE_NGINX" == "yes" ]]; then
  print_info "Rendering NGINX location snippet..."
  LOCATION_CONTENT="$(render_template "$TEMPLATES/nginx/location.conf.tpl")"

  # Derive filename from path: /dhis2/test -> dhis2-test.conf ; / -> <instance>.conf
  FILE_STEM="$(echo "$NGINX_PATH" | sed -E 's:^/::; s:/:-:g')"
  [[ -n "$FILE_STEM" ]] || FILE_STEM="$CT_HOSTNAME_SLUG"
  LOCATION_FILENAME="${FILE_STEM}.conf"

  # Create temp files to push
  LOC_TMP="$(mktemp)"
  echo "$LOCATION_CONTENT" > "$LOC_TMP"

  INJECT_TMP="$(mktemp)"
  cp "$TEMPLATES/nginx/vhost-inject.sh.tpl" "$INJECT_TMP"
  chmod +x "$INJECT_TMP"

  MINVHOST_TMP="$(mktemp)"
  MINVHOST_CONTENT="$(render_template "$TEMPLATES/nginx/minimal-vhost.conf.tpl")"
  echo "$MINVHOST_CONTENT" > "$MINVHOST_TMP"

  print_info "Pushing NGINX artifacts to CT ${NGINX_CTID}..."
  pct push "$NGINX_CTID" "$LOC_TMP" /root/dhis2-location.conf -p
  pct push "$NGINX_CTID" "$INJECT_TMP" /root/nginx-vhost-inject.sh -p
  pct push "$NGINX_CTID" "$MINVHOST_TMP" /root/minimal-vhost.conf -p

  rm -f "$LOC_TMP" "$INJECT_TMP" "$MINVHOST_TMP"

  print_info "Installing/configuring NGINX in CT ${NGINX_CTID}..."
  pct exec "$NGINX_CTID" -- bash -lc "
    set -euo pipefail
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y nginx

    mkdir -p /etc/nginx/locations
    cp /root/dhis2-location.conf /etc/nginx/locations/${LOCATION_FILENAME}

    VHOST=/etc/nginx/sites-available/${NGINX_VHOST_FILE}
    if [[ ! -f \"\$VHOST\" ]]; then
      echo '[WARN] Vhost does not exist, creating minimal vhost: ${NGINX_VHOST_FILE}'
      cp /root/minimal-vhost.conf \"\$VHOST\"
    fi

    ln -sfn \"\$VHOST\" /etc/nginx/sites-enabled/${NGINX_VHOST_FILE}
    rm -f /etc/nginx/sites-enabled/default || true

    chmod +x /root/nginx-vhost-inject.sh
    /root/nginx-vhost-inject.sh '${NGINX_VHOST_FILE}'

    nginx -t
    systemctl enable --now nginx >/dev/null 2>&1 || true
    systemctl reload nginx >/dev/null 2>&1 || true
  "

  print_ok "NGINX configured in CT ${NGINX_CTID}"
  print_ok "Location: /etc/nginx/locations/${LOCATION_FILENAME}"
  print_ok "Vhost:    /etc/nginx/sites-available/${NGINX_VHOST_FILE} (enabled)"
  print_ok "Public:   ${NGINX_BASE_URL}"
fi

# ----------------------------
# Summary
# ----------------------------
echo ""
echo "============================================================"
print_ok "DONE"
echo "DHIS2 CTID:   ${CTID}"
echo "DHIS2 host:   ${CT_HOSTNAME} (${CT_IP_CIDR})"
echo "DB:          ${DB_NAME} / ${DB_USER}"
echo "Tomcat:      http://${DHIS2_IP}:${TOMCAT_HTTP_PORT}/"
if [[ "$ENABLE_NGINX" == "yes" ]]; then
  echo "NGINX CTID:   ${NGINX_CTID}"
  echo "NGINX path:   ${NGINX_PATH}"
  echo "Base URL:     ${NGINX_BASE_URL}"
  echo "Vhost file:   ${NGINX_VHOST_FILE}"
fi
echo "============================================================"
echo ""
