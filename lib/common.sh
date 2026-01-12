#!/usr/bin/env bash
set -euo pipefail

# ----------------------------
# Logging (Pulse-like)
# ----------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

print_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
print_ok()    { echo -e "${GREEN}[ OK ]${NC} $*"; }
print_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
print_error() { echo -e "${RED}[ERR ]${NC} $*" >&2; }

die() { print_error "$*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

# ----------------------------
# Prompt helpers
# ----------------------------
prompt() {
  local label="$1"; local default="${2:-}"; local val
  if [[ -n "$default" ]]; then
    read -r -p "${label} [${default}]: " val
    echo "${val:-$default}"
  else
    read -r -p "${label}: " val
    echo "$val"
  fi
}

slugify() {
  echo "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+|-+$//g'
}

random_password() {
  tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24; echo
}

# ----------------------------
# Requested: container detection + cleanup state + safe systemctl
# ----------------------------
CURRENT_INSTALL_CTID="${CURRENT_INSTALL_CTID:-}"
DETECTED_CTID="${DETECTED_CTID:-}"

IN_CONTAINER="${IN_CONTAINER:-false}"
IN_DOCKER="${IN_DOCKER:-false}"

CONTAINER_CREATED_FOR_CLEANUP="${CONTAINER_CREATED_FOR_CLEANUP:-false}"

detect_lxc_ctid() {
    local ctid=""

    if [[ -r /proc/1/cgroup ]]; then
        ctid=$(sed 's/\\x2d/-/g' /proc/1/cgroup 2>/dev/null | grep -Eo '(lxc|machine-lxc)-[0-9]+' | tail -n1 | grep -Eo '[0-9]+' | tail -n1)
        if [[ -n "$ctid" ]]; then
            echo "$ctid"
            return
        fi
    fi

    if command -v hostname >/dev/null 2>&1; then
        ctid=$(hostname 2>/dev/null || true)
        if [[ "$ctid" =~ ^[0-9]+$ ]]; then
            echo "$ctid"
            return
        fi
    fi

    if command -v hostnamectl >/dev/null 2>&1; then
        ctid=$(hostnamectl hostname 2>/dev/null || true)
        if [[ "$ctid" =~ ^[0-9]+$ ]]; then
            echo "$ctid"
            return
        fi
    fi

    if command -v findmnt >/dev/null 2>&1; then
        local mount_src
        mount_src=$(findmnt -no SOURCE / 2>/dev/null || true)
        if [[ "$mount_src" =~ -([0-9]+)-disk ]]; then
            echo "${BASH_REMATCH[1]}"
            return
        fi
    fi

    if command -v df >/dev/null 2>&1; then
        local root_src
        root_src=$(df -P / 2>/dev/null | awk 'NR==2 {print $1}')
        if [[ "$root_src" =~ -([0-9]+)-disk ]]; then
            echo "${BASH_REMATCH[1]}"
            return
        fi
    fi
}

auto_detect_container_environment() {
    if [[ "$IN_CONTAINER" == "true" ]]; then
        if [[ -z "$DETECTED_CTID" ]]; then
            DETECTED_CTID=$(detect_lxc_ctid 2>/dev/null || true)
        fi
        return
    fi

    local virt_type=""
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        virt_type=$(systemd-detect-virt --container 2>/dev/null || true)
        if [[ -n "$virt_type" && "$virt_type" != "none" ]]; then
            IN_CONTAINER=true
            if [[ "$virt_type" == "docker" ]]; then
                IN_DOCKER=true
            fi
        fi
    fi

    if [[ "$IN_CONTAINER" != "true" ]]; then
        if [[ -f /.dockerenv ]] || grep -qa docker /proc/1/cgroup 2>/dev/null || grep -qa docker /proc/self/cgroup 2>/dev/null; then
            IN_CONTAINER=true
            IN_DOCKER=true
        elif grep -qaE '(lxc|machine-lxc)' /proc/1/cgroup 2>/dev/null; then
            IN_CONTAINER=true
        elif [[ -r /proc/1/environ ]] && grep -qa 'container=lxc' /proc/1/environ 2>/dev/null; then
            IN_CONTAINER=true
        fi
    fi

    if [[ "$IN_CONTAINER" == "true" ]]; then
        if [[ -z "$DETECTED_CTID" ]]; then
            DETECTED_CTID=$(detect_lxc_ctid 2>/dev/null || true)
        fi
    fi
}

handle_install_interrupt() {
    echo ""
    print_error "Installation cancelled"
    if [[ -n "${CURRENT_INSTALL_CTID}" ]] && [[ "${CONTAINER_CREATED_FOR_CLEANUP}" == "true" ]]; then
        print_info "Cleaning up container ${CURRENT_INSTALL_CTID}..."
        pct stop "${CURRENT_INSTALL_CTID}" 2>/dev/null || true
        sleep 2
        pct destroy "${CURRENT_INSTALL_CTID}" 2>/dev/null || true
    fi
    exit 1
}

safe_systemctl() {
    local action="$1"
    shift
    timeout 5 systemctl "$action" "$@" 2>/dev/null || {
        if [[ "$action" == "daemon-reload" ]]; then
            return 0
        elif [[ "$action" == "start" || "$action" == "enable" ]]; then
            print_info "Note: systemctl $action failed (may be in unprivileged container)"
            return 1
        else
            return 1
        fi
    }
}

# ----------------------------
# Template rendering (very small, no envsubst dependency)
# Usage: render_template in.tpl out.file KEY=VALUE ...
# Replaces {{KEY}} tokens.
# ----------------------------
render_template() {
  local in_tpl="$1" out_file="$2"; shift 2
  local tmp
  tmp="$(mktemp)"
  cp "$in_tpl" "$tmp"
  local kv key val
  for kv in "$@"; do
    key="${kv%%=*}"
    val="${kv#*=}"
    # escape backslashes and ampersands for sed replacement
    val="${val//\\/\\\\}"
    val="${val//&/\\&}"
    sed -i "s/{{${key}}}/${val}/g" "$tmp"
  done
  mkdir -p "$(dirname "$out_file")"
  mv "$tmp" "$out_file"
}
