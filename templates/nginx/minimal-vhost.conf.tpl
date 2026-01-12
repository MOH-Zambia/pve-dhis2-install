server {
  listen 80;
  server_name {{NGINX_SERVER_NAME}};

  # Include DHIS2 (and other) location snippets
  include /etc/nginx/locations/*.conf;
}
