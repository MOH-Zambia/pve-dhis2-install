# DHIS2 reverse-proxy location for {{INSTANCE_NAME}}
# Public: {{NGINX_BASE_URL}}
# Path: {{NGINX_PATH}}/
# Upstream: http://{{DHIS2_IP}}:{{TOMCAT_HTTP_PORT}}

location {{NGINX_PATH}}/ {
  client_max_body_size 200m;

  proxy_set_header Host $host;
  proxy_set_header X-Real-IP $remote_addr;
  proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  proxy_set_header X-Forwarded-Proto $scheme;

  # When publishing DHIS2 on a subpath, rewrite to / for the upstream
  rewrite ^{{NGINX_PATH}}/(.*)$ /$1 break;

  proxy_pass http://{{DHIS2_IP}}:{{TOMCAT_HTTP_PORT}}/;
  proxy_read_timeout 600s;
  proxy_connect_timeout 30s;
}
