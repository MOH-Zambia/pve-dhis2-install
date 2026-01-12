# DHIS2 configuration
# Rendered by pve-dhis2-install

connection.dialect = org.hibernate.dialect.PostgreSQLDialect
connection.driver_class = org.postgresql.Driver
connection.url = jdbc:postgresql://localhost:5432/{{DB_NAME}}
connection.username = {{DB_USER}}
connection.password = {{DB_PASS}}

# Connection pool
connection.pool.max_size = 40
connection.pool.min_size = 5

# Optional public URL (recommended behind reverse proxy)
# server.base.url = https://dhis2.example.org{{NGINX_PATH}}
{{SERVER_BASE_URL_LINE}}
