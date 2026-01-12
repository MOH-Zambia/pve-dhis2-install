[Unit]
Description=Apache Tomcat 10 (DHIS2)
After=network.target postgresql.service

[Service]
Type=forking

User={{TOMCAT_USER}}
Group={{TOMCAT_GROUP}}

Environment="CATALINA_BASE={{TOMCAT_BASE}}/current"
Environment="CATALINA_HOME={{TOMCAT_BASE}}/current"
Environment="CATALINA_PID={{TOMCAT_BASE}}/current/temp/tomcat.pid"

ExecStart={{TOMCAT_BASE}}/current/bin/startup.sh
ExecStop={{TOMCAT_BASE}}/current/bin/shutdown.sh

SuccessExitStatus=143
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
