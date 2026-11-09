#!/bin/bash
# Test web server for the workload VMs (Compute Engine startup-script).
#
# Serves a page on :80 with this VM's private IP, name and zone, read from the
# metadata server when the service starts. Uses only what ships with the
# Debian image (python3, curl), so it works before the firewalls pass traffic.
#
# Startup scripts run on every boot, so this is idempotent. To (re)install on
# a running VM:
#   gcloud compute ssh <name> --zone <zone> --tunnel-through-iap \
#     --command 'sudo google_metadata_script_runner startup'
set -euo pipefail

mkdir -p /opt/web /var/www

cat > /opt/web/render.sh <<'RENDER'
#!/bin/bash
set -euo pipefail
md() { curl -sf -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/instance/$1"; }
IP=$(md network-interfaces/0/ip)
NAME=$(md name)
ZONE=$(md zone | awk -F/ '{print $NF}')
cat > /var/www/index.html <<HTML
<!doctype html>
<html><head><title>$IP</title></head>
<body style="font-family:sans-serif;margin:3em">
<h1>$IP</h1>
<p>instance $NAME &middot; $ZONE</p>
</body></html>
HTML
# Plain-text variant for scripts: curl http://<floating-ip>/ip
echo "$IP" > /var/www/ip
RENDER
chmod 755 /opt/web/render.sh

cat > /etc/systemd/system/web-test.service <<'UNIT'
[Unit]
Description=Test web server (shows instance IP from the metadata server)
After=network-online.target
Wants=network-online.target

[Service]
ExecStartPre=/opt/web/render.sh
ExecStart=/usr/bin/python3 -m http.server 80 --directory /var/www
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable web-test.service
systemctl restart web-test.service
