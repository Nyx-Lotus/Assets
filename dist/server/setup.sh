#!/usr/bin/env bash
# MarketVoyager sync server: install or update on a Debian/Ubuntu VM (made for a Google Cloud e2-micro).
#
#   Check only (changes nothing):  curl -fsSL <this file's URL> | sudo bash
#   Install or update:             curl -fsSL <this file's URL> | sudo bash -s -- sync.yourdomain.com
#
# Installs: the ASP.NET Core 10 runtime (/opt/dotnet), the server (/opt/mvsync, runs as user "mvsync" on 127.0.0.1:5199),
# Caddy from its official apt repo (HTTPS with a free Let's Encrypt certificate), a 1 GB swap file if there's no swap.
# Data: /var/lib/mvsync (SQLite + daily backups). Config: /etc/mvsync/config.json. Re-running only updates; data stays.
set -euo pipefail

FEED="${MVSYNC_FEED:-https://raw.githubusercontent.com/Nyx-Lotus/assets/data/dist/server}"
DOMAIN="${1:-}"
DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN%%/*}"
REPORT=()
note() { REPORT+=("$1"); echo "• $1"; }
die() { echo; echo "STOPPED: $1"; echo; print_report; exit 1; }
print_report() {
  echo
  echo "==================== MVSYNC REPORT (paste this to Claude) ===================="
  for line in "${REPORT[@]}"; do echo "$line"; done
  echo "==============================================================================="
}

[ "$(id -u)" -eq 0 ] || { echo "Run it with sudo (… | sudo bash)."; exit 1; }
command -v apt-get >/dev/null || die "This script needs a Debian or Ubuntu VM (no apt-get here)."

# ───────────── what's here ─────────────
. /etc/os-release 2>/dev/null || true
note "OS: ${PRETTY_NAME:-unknown}, $(uname -m), kernel $(uname -r)"
note "RAM: $(free -m | awk '/^Mem:/{print $2" MB total, "$7" MB available"}'); swap: $(free -m | awk '/^Swap:/{print $2" MB"}')"
note "Disk /: $(df -h / | awk 'NR==2{print $4" free of "$2}')"
MD="http://metadata.google.internal/computeMetadata/v1"
EXT_IP="$(curl -fs -m 3 -H 'Metadata-Flavor: Google' "$MD/instance/network-interfaces/0/access-configs/0/external-ip" || true)"
ZONE="$(curl -fs -m 3 -H 'Metadata-Flavor: Google' "$MD/instance/zone" | awk -F/ '{print $NF}' || true)"
MTYPE="$(curl -fs -m 3 -H 'Metadata-Flavor: Google' "$MD/instance/machine-type" | awk -F/ '{print $NF}' || true)"
TAGS="$(curl -fs -m 3 -H 'Metadata-Flavor: Google' "$MD/instance/tags" || true)"
note "Google Cloud: ${MTYPE:-?} in ${ZONE:-?}, external IP ${EXT_IP:-none found}, network tags ${TAGS:-none}"
case "$TAGS" in *https-server*) note "Firewall tag https-server: yes";; *) note "Firewall tag https-server: NO (tick 'Allow HTTPS traffic' and 'Allow HTTP traffic' on the VM's Edit page)";; esac
LISTEN="$(ss -ltnpH 2>/dev/null | awk '{print $4" "$6}' | grep -E ':(80|443|5199) ' || true)"
note "Already listening on 80/443/5199: ${LISTEN:-nothing}"
[ -f /etc/mvsync/config.json ] && note "MarketVoyager sync: already installed ($(cat /opt/mvsync/VERSION 2>/dev/null || echo '?'))" || note "MarketVoyager sync: not installed yet"

if [ -z "$DOMAIN" ]; then
  note "Check only: nothing was changed. Run again with your domain to install."
  print_report; exit 0
fi
[[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "\"$DOMAIN\" doesn't look like a domain name."
[ "$(uname -m)" = "x86_64" ] || die "Only x86_64 VMs are supported (this is $(uname -m))."
if echo "$LISTEN" | grep -E ':(80|443) ' | grep -vq caddy; then die "Something other than Caddy already uses port 80 or 443: $LISTEN"; fi
DNS_IP="$(getent ahostsv4 "$DOMAIN" | awk 'NR==1{print $1}' || true)"
note "DNS: $DOMAIN -> ${DNS_IP:-nothing yet}$([ -n "$EXT_IP" ] && [ "$DNS_IP" = "$EXT_IP" ] && echo ' (matches this VM)' || echo " (this VM is ${EXT_IP:-?})")"

export DEBIAN_FRONTEND=noninteractive
# Debian's automatic updates can hold apt's lock for a while on a fresh VM: wait for it instead of failing.
APT=(apt-get -o DPkg::Lock::Timeout=900 -o Acquire::Retries=3)
echo "Installing packages… (if Debian is busy updating itself, this waits for it)"
"${APT[@]}" update -qq
"${APT[@]}" install -y -qq curl ca-certificates tar gzip gnupg >/dev/null

# ───────────── swap (an e2-micro has 1 GB of RAM) ─────────────
if [ "$(free -m | awk '/^Swap:/{print $2}')" = "0" ]; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  note "Added a 1 GB swap file"
fi

# ───────────── .NET runtime ─────────────
if ! /opt/dotnet/dotnet --list-runtimes 2>/dev/null | grep -q '^Microsoft.AspNetCore.App 10\.'; then
  echo "Installing the ASP.NET Core 10 runtime…"
  curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh
  bash /tmp/dotnet-install.sh --runtime aspnetcore --channel 10.0 --install-dir /opt/dotnet >/dev/null
fi
note "Runtime: $(/opt/dotnet/dotnet --list-runtimes | grep AspNetCore | tail -1 | awk '{print $1" "$2}')"

# ───────────── the server ─────────────
id mvsync >/dev/null 2>&1 || useradd --system --home-dir /var/lib/mvsync --shell /usr/sbin/nologin mvsync
install -d -o mvsync -g mvsync -m 750 /var/lib/mvsync /etc/mvsync
install -d -m 755 /opt/mvsync
LATEST="$(curl -fsSL "$FEED/latest.txt?t=$(date +%s)" || true)"
VERSION=""; SHA=""; read -r VERSION SHA <<< "$LATEST" || true
[ -n "$VERSION" ] && [ -n "$SHA" ] || die "Couldn't read $FEED/latest.txt"
if [ "$(cat /opt/mvsync/VERSION 2>/dev/null)" != "$VERSION" ]; then
  echo "Downloading the server $VERSION…"
  curl -fsSL "$FEED/mvsync-$VERSION.tar.gz" -o /tmp/mvsync.tar.gz
  echo "$SHA  /tmp/mvsync.tar.gz" | sha256sum -c --quiet - || die "The download's checksum didn't match; nothing was changed."
  rm -rf /opt/mvsync/app-new && mkdir -p /opt/mvsync/app-new && tar -xzf /tmp/mvsync.tar.gz -C /opt/mvsync/app-new
  if [ -d /opt/mvsync/app ]; then rm -rf /opt/mvsync/app-prev; mv /opt/mvsync/app /opt/mvsync/app-prev; fi
  mv /opt/mvsync/app-new /opt/mvsync/app
  echo "$VERSION" > /opt/mvsync/VERSION
  note "Server $VERSION installed$([ -d /opt/mvsync/app-prev ] && echo ' (previous version kept in /opt/mvsync/app-prev)')"
else
  note "Server $VERSION already current"
fi
cat > /usr/local/bin/mvsync <<'EOF'
#!/usr/bin/env bash
# mvsync status | password | owner-code | backup | update
if [ "${1:-}" = update ]; then
  DOMAIN="$(awk 'NR==1{print $1}' /etc/caddy/Caddyfile)"
  curl -fsSL "https://raw.githubusercontent.com/Nyx-Lotus/assets/data/dist/server/setup.sh?t=$(date +%s)" | sudo bash -s -- "$DOMAIN"
  exit
fi
if [ "$(id -un)" = mvsync ]; then exec env MVSYNC_CONFIG=/etc/mvsync/config.json /opt/dotnet/dotnet /opt/mvsync/app/mvsync.dll "$@"; fi
exec sudo -u mvsync env MVSYNC_CONFIG=/etc/mvsync/config.json /opt/dotnet/dotnet /opt/mvsync/app/mvsync.dll "$@"
EOF
chmod 755 /usr/local/bin/mvsync
# The first run's owner code and web password go to a root-only file right away, so a run that stops later still shows them next time.
SECRETS=/root/mvsync-first-run.txt
if [ ! -f /etc/mvsync/config.json ]; then (umask 077; mvsync init "$DOMAIN" > "$SECRETS"); else mvsync init "$DOMAIN" >/dev/null; fi

cat > /etc/systemd/system/mvsync.service <<'EOF'
[Unit]
Description=MarketVoyager sync server
After=network-online.target
Wants=network-online.target

[Service]
User=mvsync
Group=mvsync
Environment=MVSYNC_CONFIG=/etc/mvsync/config.json
Environment=DOTNET_gcServer=0
Environment=DOTNET_GCHeapHardLimit=0xC000000
Environment=DOTNET_CLI_TELEMETRY_OPTOUT=1
ExecStart=/opt/dotnet/dotnet /opt/mvsync/app/mvsync.dll
Restart=always
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/lib/mvsync /etc/mvsync
MemoryMax=350M

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable mvsync >/dev/null 2>&1
systemctl restart mvsync

# ───────────── Caddy (HTTPS) ─────────────
if ! command -v caddy >/dev/null; then
  echo "Installing Caddy…"
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
  chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
  "${APT[@]}" update -qq && "${APT[@]}" install -y -qq caddy >/dev/null
fi
# Other services on this VM can have their own address: one file each in /etc/caddy/sites, picked up by the import line.
# The import has to stay at the bottom, because "mvsync update" reads this server's domain from line 1.
# Caddy only takes new settings on a reload, and keeps the old ones if that fails. So the new file is checked first, and a
# running Caddy is never restarted here: with a mistake in any file, a restart would take every site down.
mkdir -p /etc/caddy/sites
cat > /etc/caddy/Caddyfile.new <<EOF
$DOMAIN {
	encode gzip
	header -Server
	reverse_proxy 127.0.0.1:5199
}

import /etc/caddy/sites/*.caddy
EOF
systemctl enable caddy >/dev/null 2>&1
if ! CADDY_CHECK="$(caddy validate --config /etc/caddy/Caddyfile.new --adapter caddyfile 2>&1)"; then
  rm -f /etc/caddy/Caddyfile.new
  note "Caddy: REFUSED the new settings, so nothing about it was changed: $(tail -1 <<< "$CADDY_CHECK" | cut -c1-300)"
else
  if [ -f /etc/caddy/Caddyfile ]; then cp -p /etc/caddy/Caddyfile /etc/caddy/Caddyfile.previous; fi
  mv /etc/caddy/Caddyfile.new /etc/caddy/Caddyfile
  if ! systemctl is-active --quiet caddy; then
    systemctl restart caddy || note "Caddy: didn't start (see: journalctl -u caddy -n 50)"
  elif ! systemctl reload caddy; then
    if [ -f /etc/caddy/Caddyfile.previous ]; then cp -p /etc/caddy/Caddyfile.previous /etc/caddy/Caddyfile; fi
    note "Caddy: couldn't load the new settings, so it keeps running with the old ones (see: journalctl -u caddy -n 50)"
  fi
fi
note "Caddy: $(caddy version | awk '{print $1}')"

# ───────────── does it answer? ─────────────
echo "Waiting for the server and the HTTPS certificate…"
LOCAL=""; HTTPS=""
for _ in $(seq 1 30); do LOCAL="$(curl -fs -m 3 http://127.0.0.1:5199/ || true)"; [ -n "$LOCAL" ] && break; sleep 1; done
note "Server on 127.0.0.1:5199: $([ -n "$LOCAL" ] && echo answering || echo 'NOT answering (see: journalctl -u mvsync -n 50)')"
for _ in $(seq 1 45); do HTTPS="$(curl -fs -m 5 --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/" || true)"; [ -n "$HTTPS" ] && break; sleep 2; done
if [ -n "$HTTPS" ]; then note "HTTPS https://$DOMAIN: working (certificate issued)"
else note "HTTPS https://$DOMAIN: not yet. Caddy says: $(journalctl -u caddy -n 40 --no-pager 2>/dev/null | grep -Eo '"(error|msg)":"[^"]{0,160}' | tail -3 | tr '\n' ' ')"; fi
note "Services: mvsync $(systemctl is-active mvsync), caddy $(systemctl is-active caddy); memory in use $(free -m | awk '/^Mem:/{print $3" MB"}')"

print_report
if [ -s "$SECRETS" ]; then
  echo
  echo "These two are yours. Keep them (a password manager is ideal); you don't need to send them to Claude:"
  cat "$SECRETS"
  rm -f "$SECRETS"
fi
echo
echo "Web page: https://$DOMAIN/admin    Commands: mvsync status | mvsync password | mvsync owner-code | mvsync backup | mvsync update"
