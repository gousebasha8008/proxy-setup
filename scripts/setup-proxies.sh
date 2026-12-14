#!/usr/bin/env bash
# setup-proxies.sh — SOCKS5 (Dante) + HTTP/HTTPS (Squid) on every IP of each subnet
# Usage: sudo ./setup-proxies.sh socks | http | both
# Fresh servers only: the http part replaces /etc/squid/squid.conf (a backup is kept).
set -euo pipefail

MODE="${1:-both}"
PROXY_USER="proxyuser"
SUBNETS=(
  # prefix       first last socks http
  "203.0.113     1     254  3129  3128"
  "198.51.100    1     254  3134  3133"
)

[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }
case "$MODE" in socks|http|both) ;; *) echo "Usage: $0 socks|http|both"; exit 1;; esac

read -rsp "Password for $PROXY_USER: " PW; echo
[[ ${#PW} -ge 10 ]] || { echo "Use at least 10 characters"; exit 1; }

each_ip() {  # prints: ip socks-port http-port
  local s; for s in "${SUBNETS[@]}"; do set -- $s
    for i in $(seq "$2" "$3"); do echo "$1.$i $4 $5"; done
  done
}

backup() {
  B=/root/proxy-backup-$(date +%Y%m%d-%H%M); mkdir -p "$B"
  cp -a /etc/danted.conf /etc/squid "$B"/ 2>/dev/null || true
  echo "Backup: $B"
}

check_ips() {   # IPs are bound by /etc/network-ips.sh (root cron, every minute)
  local missing=0
  while read -r ip _; do
    ip -4 -o addr show | grep -q " $ip/" || missing=$((missing+1))
  done < <(each_ip)
  if (( missing > 0 )); then
    echo "$missing IPs are not on the server yet. Add the subnets to /etc/network-ips.sh,"
    echo "run it once (bash /etc/network-ips.sh), then run this script again."; exit 1
  fi
  echo "All $(each_ip | wc -l) IPs are bound"
}

tune() {
  cat > /etc/sysctl.d/90-proxy.conf <<'EOF'
fs.file-max = 2097152
net.core.somaxconn = 65535
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
EOF
  sysctl --system >/dev/null
}

setup_socks() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q dante-server >/dev/null || true
  id "$PROXY_USER" &>/dev/null || useradd -M -s /usr/sbin/nologin "$PROXY_USER"
  echo "$PROXY_USER:$PW" | chpasswd
  {
    echo "logoutput: syslog"
    each_ip | awk '{print "internal: "$1" port = "$2}'
    each_ip | awk '{print "external: "$1}'
    echo "external.rotation: same-same"
    echo "user.privileged: root"
    echo "user.notprivileged: nobody"
    echo "socksmethod: username"
    echo "client pass { from: 0.0.0.0/0 to: 0.0.0.0/0
  log: error }"
    for p in 25 465 587; do
      echo "socks block { from: 0.0.0.0/0 to: 0.0.0.0/0 port = $p
  log: connect error }"
    done
    echo "socks pass { from: 0.0.0.0/0 to: 0.0.0.0/0
  command: bind connect udpassociate
  protocol: tcp udp
  socksmethod: username
  user: $PROXY_USER
  log: error }"
    echo "socks pass { from: 0.0.0.0/0 to: 0.0.0.0/0
  command: bindreply udpreply
  log: error }"
  } > /etc/danted.conf
  mkdir -p /etc/systemd/system/danted.service.d
  printf '[Unit]\nStartLimitIntervalSec=0\n[Service]\nLimitNOFILE=1048576\nRestart=on-failure\nRestartSec=5\n' \
    > /etc/systemd/system/danted.service.d/override.conf
  systemctl daemon-reload
  danted -V -f /etc/danted.conf
  systemctl enable danted >/dev/null 2>&1
  systemctl restart danted
  echo "SOCKS5 listeners: $(ss -ltnH | awk '{print $4}' | grep -cE ':('"$(each_ip | awk '{print $2}' | sort -u | paste -sd'|')"')$')"
}

setup_http() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q squid apache2-utils >/dev/null
  local u="${PROXY_USER,,}"          # Squid lowercases usernames before checking
  [[ -f /etc/squid/passwd ]] || install -m 640 -o proxy -g proxy /dev/null /etc/squid/passwd
  htpasswd -b /etc/squid/passwd "$u" "$PW"
  chown proxy:proxy /etc/squid/passwd; chmod 640 /etc/squid/passwd
  {
    echo "auth_param basic program /usr/lib/squid/basic_ncsa_auth /etc/squid/passwd"
    echo "auth_param basic realm proxy"
    echo "auth_param basic credentialsttl 2 hours"
    echo "acl auth proxy_auth REQUIRED"
    echo "acl SSL_ports port 443"
    echo "acl Safe_ports port 80 443 1025-65535"
    local s; for s in "${SUBNETS[@]}"; do set -- $s
      echo "http_port $5"
      echo "acl proxy_ips localip $1.$2-$1.$3"
      echo "acl net_$5 localip $1.$2-$1.$3"
      echo "acl port_$5 localport $5"
    done
    echo "http_access deny !Safe_ports"
    echo "http_access deny CONNECT !SSL_ports"
    echo "http_access deny !proxy_ips"
    for s in "${SUBNETS[@]}"; do set -- $s; echo "http_access deny port_$5 !net_$5"; done
    echo "http_access allow auth"
    echo "http_access deny all"
    echo "forwarded_for delete"
    echo "via off"
    echo "cache deny all"
    echo "max_filedescriptors 65535"
    echo "access_log daemon:/var/log/squid/access.log squid"
    each_ip | awk '{n=$1; gsub(/\./,"_",n); print "acl ip_"n" localip "$1; print "tcp_outgoing_address "$1" ip_"n}'
  } > /etc/squid/squid.conf
  mkdir -p /etc/systemd/system/squid.service.d
  printf '[Service]\nLimitNOFILE=1048576\n' \
    > /etc/systemd/system/squid.service.d/override.conf
  systemctl daemon-reload
  if squid -k parse 2>&1 | grep -qiE 'fatal|error'; then
    echo "squid.conf has errors — not restarting"; squid -k parse; exit 1
  fi
  systemctl enable squid >/dev/null 2>&1
  systemctl restart squid
}

open_firewall() {
  ufw status 2>/dev/null | grep -q 'Status: active' || return 0
  local s; for s in "${SUBNETS[@]}"; do set -- $s
    if [[ $MODE != http ]];  then ufw allow "$4"/tcp >/dev/null; fi
    if [[ $MODE != socks ]]; then ufw allow "$5"/tcp >/dev/null; fi
  done
}

check_ips
backup
tune
if [[ $MODE != http ]];  then setup_socks; fi
if [[ $MODE != socks ]]; then setup_http;  fi
open_firewall
unset PW
echo "Done. Test from another machine:"
for s in "${SUBNETS[@]}"; do set -- $s
  if [[ $MODE != http ]];  then echo "  curl --socks5-hostname $1.$2:$4 --proxy-user '$PROXY_USER:PASSWORD' https://api.ipify.org"; fi
  if [[ $MODE != socks ]]; then echo "  curl -x http://$1.$2:$5 --proxy-user '$PROXY_USER:PASSWORD' https://api.ipify.org"; fi
done
