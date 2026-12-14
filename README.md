# Proxy server setup — SOCKS5 (Dante) + HTTP/HTTPS (Squid)

Build proxies from scratch on Ubuntu 22.04 / 24.04, where **every IP in your subnets is its own proxy** and traffic leaves from that same IP. Login is **username + password** for both protocols.

```
Client ──(user + password)──►  IP:3129  Dante  (SOCKS5)      ──►  Internet, source = IP
                          └──►  IP:3128  Squid  (HTTP/HTTPS)  ──►  Internet, source = IP
```

| Folder / file | What it is |
|---|---|
| `README.md` | This guide: every step, with why and when |
| `scripts/setup-proxies.sh` | One script: `socks`, `http` or `both` |
| `scripts/test-proxies.sh` | Tests every proxy from another machine |
| `examples/network-ips.sh` | How our servers bind the IPs (cron, every minute) |

## Contents

- [Plan the ports](#plan-the-ports-before-you-start)
- [Step 1 · Prepare the server](#prepare-the-server)
- [Option A · SOCKS5 only (Dante)](#socks5-only--dante)
- [Option B · HTTP/HTTPS only (Squid)](#httphttps-only--squid)
- [Option C · Both together](#both-together--one-script)
- [Test every proxy](#test-every-proxy-before-handing-them-out)
- [Operate](#operate)
- [Troubleshoot](#troubleshoot)

## Plan the ports before you start

Give each /24 subnet its own SOCKS5 port and its own HTTP port. A client connects to `IP:port`, and the proxy uses that same IP as the source address. Any IP on the wrong subnet's port, and the server's main IP, are refused.

| Subnet | SOCKS5 port | HTTP/HTTPS port |
|---|---|---|
| 203.0.113.1 – .254 | **3129** | **3128** |
| 198.51.100.1 – .254 | **3134** | **3133** |

1. **1 · Prepare** — Check IPs, tune the kernel, back up
2. **2 · SOCKS5** — Dante with a system user
3. **3 · HTTP** — Squid with an htpasswd user
4. **4 · Test** — Every IP exits as itself

Examples use documentation ranges `203.0.113.0/24` and `198.51.100.0/24`, user `proxyuser` and interface `eth0`. Replace them with yours. Run everything as root.

> **On a server that already runs proxies**, don't replace its configs. Read the current setup first (`systemctl list-units | grep -E 'squid|danted'`, `ss -ltnp`), then only add what's missing — for example a new user (see [Operate](#operate)).

*Step 1 · both protocols*

## Prepare the server

Do this once on every new proxy server, before installing Dante or Squid. Each proxy can only listen on and send from an IP that is on the server's network card.

### 1.1 · Check the IPs are bound — /etc/network-ips.sh

Our servers already bind every proxy IP with `/etc/network-ips.sh`, which root's cron runs every minute. Nothing else is needed at boot: within a minute of starting, all IPs are back.

**/etc/network-ips.sh — example layout**

```bash
# /etc/network-ips.sh  (already on our servers — root cron runs it every minute)
#!/bin/bash

add_ip() {
    ip addr add "$1" dev bond0 2>/dev/null || true
}

# 203.0.113.0/24
for i in $(seq 1 254); do
    add_ip 203.0.113.$i/32
done

# 198.51.100.0/24
for i in $(seq 1 254); do
    add_ip 198.51.100.$i/32
done

exit 0
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `add_ip 203.0.113.$i/32` | Puts one IP on the card. /32 means just that address, so the provider's routing isn't changed. |
| `dev bond0` | The uplink interface. Check yours with `ip -br link` (bond0, eth0, eno1…). |
| `2>/dev/null \|\| true` | If the IP is already there, the error is hidden and the script carries on. That's why it's safe to run every minute. |
| `cron * * * * *` | Runs it every minute, so the IPs come back by themselves after a reboot or a network restart. |

> **When to use:** New subnet: add a block for it to the script, then run `bash /etc/network-ips.sh` once so you don't wait for cron.

**check before you start**

```bash
crontab -l | grep network-ips          # expect: * * * * * /etc/network-ips.sh
grep '/24' /etc/network-ips.sh          # the subnets it binds
ip -4 -o addr show | grep -c '203\.0\.113\.'    # expect 254
ip -4 -o addr show | grep -c '198\.51\.100\.'   # expect 254
```

### 1.2 · Kernel limits

One proxy server holds thousands of open connections at once. Ubuntu's defaults are set for an ordinary server and run out under proxy load, which shows up as random timeouts and "too many open files".

**/etc/sysctl.d/90-proxy.conf**

```bash
cat > /etc/sysctl.d/90-proxy.conf <<'EOF'
fs.file-max = 2097152
net.core.somaxconn = 65535
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
EOF
sysctl --system >/dev/null
sysctl fs.file-max net.ipv4.ip_local_port_range   # confirm the new values
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `fs.file-max = 2097152` | Every connection is an open file. This raises the system-wide maximum to about 2 million. |
| `net.core.somaxconn = 65535` | Length of the queue of new connections waiting to be accepted. Stops connections being dropped in bursts. |
| `net.ipv4.ip_local_port_range = 10240 65535` | Ports used for outgoing connections. More ports = more connections at the same time to the same website. |
| `net.ipv4.tcp_fin_timeout = 15` | Frees closed connections after 15 s instead of 60 s. |
| `net.ipv4.tcp_tw_reuse = 1` | Lets new outgoing connections reuse ports from recently closed ones. |
| `sysctl --system` | Loads the file now. Because it lives in /etc/sysctl.d/, it also applies after every reboot. |

> **When to use:** Once per new server. Run it again only if you change a value.

### 1.3 · Back up first

**backup**

```bash
B=/root/proxy-backup-$(date +%Y%m%d-%H%M)
mkdir -p "$B"
cp -a /etc/danted.conf /etc/squid "$B"/ 2>/dev/null || true
crontab -l > "$B/root.crontab"
ls -la "$B"
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `/root/proxy-backup-DATE` | A dated folder, so older backups are never overwritten. |
| `cp -a` | Copies with the same owner, permissions and dates, so a restore works as-is. |
| `crontab -l >` | Saves root's cron jobs, including the network-ips.sh line. |

> **When to use:** Every time before you change danted.conf, squid.conf or the password files.

*Option A*

## SOCKS5 only — Dante

Dante listens on every IP (`internal`) and sends each connection out from the IP it arrived on (`external.rotation: same-same`). The login is a Linux system user that can't log in to the server.

### A1 · Install

```bash
apt-get update
apt-get install -y dante-server
# the package tries to start with a sample config and fails — expected
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `apt-get update` | Refreshes the package list so you get the current version. |
| `dante-server` | Ubuntu's official Dante package. It gives the danted service and /etc/danted.conf. |

> **When to use:** Once per server. The first start fails because of the sample config. That's normal; A4 fixes it.

### A2 · Create the username and password

Dante checks the username and password against the server's own Linux users, the same ones in `/etc/passwd` and `/etc/shadow`. So a SOCKS5 login is simply a Linux user without a shell.

**create the SOCKS5 login**

```bash
# 1. create the user: no home folder, cannot log in to the server by SSH
useradd -M -s /usr/sbin/nologin proxyuser

# 2. set the password (interactive: type it twice, nothing is shown)
passwd proxyuser

# or set it in one line, e.g. from a script:
echo 'proxyuser:Str0ng-Pass-2026' | chpasswd

# 3. check it exists
id proxyuser
getent passwd proxyuser     # last field must be /usr/sbin/nologin
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `useradd` | Creates the Linux user. |
| `-M` | No home folder: the account only exists to log in to the proxy. |
| `-s /usr/sbin/nologin` | Can't SSH or log in to the server, even with the right password. Important, because the password is shared with customers. |
| `passwd proxyuser` | Asks for the password twice and stores it as a hash in /etc/shadow. Use it when you type by hand. |
| `echo 'user:pass' \| chpasswd` | Sets the password without questions. Use it in scripts. Use single quotes so characters like $ # } aren't changed by the shell. |
| `id / getent passwd` | Confirms the user exists and has no login shell. |

> **When to use:** Once per customer login. Example: `proxyuser` for the first customer, `client2` for the next.

### More users, password changes, removal

**manage SOCKS5 users**

```bash
# example: a second customer with its own login
useradd -M -s /usr/sbin/nologin client2
echo 'client2:An0ther-Pass-77' | chpasswd
# then allow it in /etc/danted.conf:   user: proxyuser, client2
systemctl restart danted

# change a password (no restart needed — Dante checks at every login)
echo 'proxyuser:New-Pass-2027' | chpasswd

# remove a user
userdel client2
```

### A3 · Write /etc/danted.conf

The script below writes one listener and one exit address per IP. Edit only the `SUBNETS` list and `U`.

**generate danted.conf**

```bash
SUBNETS=(
  # prefix first last socks-port
  "203.0.113 1 254 3129"
  "198.51.100 1 254 3134"
)
U=proxyuser
{
  echo "logoutput: syslog"
  for s in "${SUBNETS[@]}"; do set -- $s
    for i in $(seq "$2" "$3"); do echo "internal: $1.$i port = $4"; done
  done
  for s in "${SUBNETS[@]}"; do set -- $s
    for i in $(seq "$2" "$3"); do echo "external: $1.$i"; done
  done
  cat <<EOF
external.rotation: same-same
user.privileged: root
user.notprivileged: nobody
socksmethod: username

client pass {
  from: 0.0.0.0/0 to: 0.0.0.0/0
  log: error
}
socks block {
  from: 0.0.0.0/0 to: 0.0.0.0/0 port = 25
  log: connect error
}
socks block {
  from: 0.0.0.0/0 to: 0.0.0.0/0 port = 465
  log: connect error
}
socks block {
  from: 0.0.0.0/0 to: 0.0.0.0/0 port = 587
  log: connect error
}
socks pass {
  from: 0.0.0.0/0 to: 0.0.0.0/0
  command: bind connect udpassociate
  protocol: tcp udp
  socksmethod: username
  user: $U
  log: error
}
socks pass {
  from: 0.0.0.0/0 to: 0.0.0.0/0
  command: bindreply udpreply
  log: error
}
EOF
} > /etc/danted.conf
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `internal: IP port = 3129` | Listen on this IP and port. One line per IP; each subnet gets its own port. |
| `external: IP` | An IP Dante may send traffic from. One line per IP. |
| `external.rotation: same-same` | Send out from the same IP the client connected to. Without it, everything leaves from the first IP. |
| `user.privileged: root` | Needed to read /etc/shadow to check passwords. |
| `user.notprivileged: nobody` | Everything else runs as an account with no rights. |
| `socksmethod: username` | Username and password are required. Without a login, the client is refused. |
| `client pass` | Allows anyone to connect to the port. The login check happens in the next rules. |
| `socks block … port = 25 / 465 / 587` | Blocks sending mail through the proxies. This stops spam and the mail-login abuse reports. |
| `socks pass … user: proxyuser` | Lets this user (comma-separated for more users) open TCP and UDP connections. |
| `log: error` | Logs only problems, to keep the logs small. |

> **When to use:** When you build a new server, add a subnet, or add a user to the user: line. Restart Dante afterwards.

### A4 · Start it, and start it on every boot

```bash
mkdir -p /etc/systemd/system/danted.service.d
cat > /etc/systemd/system/danted.service.d/override.conf <<'EOF'
[Unit]
StartLimitIntervalSec=0

[Service]
LimitNOFILE=1048576
Restart=on-failure
RestartSec=5
EOF
systemctl daemon-reload
danted -V -f /etc/danted.conf && echo "config OK"
systemctl enable danted
systemctl restart danted
ss -ltnH | grep -c ':3129 '   # expect 254
ss -ltnH | grep -c ':3134 '   # expect 254
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `LimitNOFILE=1048576` | Lets Dante keep up to about 1 million connections open. The default of 1,024 runs out within minutes. |
| `Restart=on-failure, RestartSec=5` | If Dante fails, systemd starts it again after 5 seconds. After a reboot Dante can start before cron has bound the IPs; it then keeps retrying until they're there. |
| `StartLimitIntervalSec=0` | Never gives up retrying. |
| `danted -V -f` | Checks the config for mistakes without starting anything. |
| `systemctl enable` | Starts Dante on every boot. |
| `ss -ltnH \| grep -c ':3129 '` | Counts listening sockets: you should see 254 per subnet. |

> **When to use:** After A3, and each time you change danted.conf. A restart drops open SOCKS5 sessions, so do it at a quiet time.

### A5 · Test from another machine

```bash
curl -s --max-time 15 --socks5-hostname 203.0.113.1:3129 \
     --proxy-user 'proxyuser:YOUR_PASSWORD' https://api.ipify.org; echo
# prints 203.0.113.1 — the proxy's own IP
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `--socks5-hostname` | Uses SOCKS5 and lets the proxy look up the website name, so DNS also goes through the proxy. |
| `--proxy-user 'user:pass'` | The login. Use single quotes around it. |
| `api.ipify.org` | Prints the IP the website sees, which must be the proxy IP itself. |

> **When to use:** After setup, and whenever a customer reports a problem.

*Option B*

## HTTP/HTTPS only — Squid

One Squid service listens on one port per subnet. For each IP, a `localip` rule and a `tcp_outgoing_address` line make the traffic leave from the IP the client connected to. HTTPS works through the CONNECT method. No headers reveal the client or the server.

### B1 · Install

```bash
apt-get update
apt-get install -y squid apache2-utils
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `squid` | The HTTP/HTTPS proxy. |
| `apache2-utils` | Provides the htpasswd tool used to create Squid logins. |

> **When to use:** Once per server.

### B2 · Create the username and password

Squid doesn't use Linux users. Its logins live in a separate file, `/etc/squid/passwd`, with one `user:hash` line per user.

**create the HTTP login**

```bash
# FIRST user only: -c creates the file (it would wipe an existing one!)
htpasswd -c /etc/squid/passwd proxyuser        # prompts for the password twice

# Squid's helper runs as user "proxy": it must be able to read the file
chown proxy:proxy /etc/squid/passwd
chmod 640 /etc/squid/passwd

# check: one line per user, the password is stored as a hash
cut -d: -f1 /etc/squid/passwd
```

> **Usernames must be lowercase in /etc/squid/passwd.** Squid converts the username a client sends to lowercase before checking it. An entry like `ProxyUser` therefore always fails with 407. Customers can still type it with capitals.

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `htpasswd -c` | Creates the file and adds the first user. Never use -c again: it would erase all existing users. |
| `htpasswd file user` | Adds a user, or changes the password if the user already exists. Asks for the password twice. |
| `-b` | Takes the password from the command line instead of asking. Use it in scripts. |
| `-D` | Deletes a user. |
| `chown proxy:proxy, chmod 640` | Squid's login checker runs as user proxy and must be able to read the file. Nobody else can. |

> **When to use:** Once per customer login. No Squid restart is needed afterwards: it notices the file has changed.

### More users, password changes, removal

**manage HTTP users**

```bash
# add another user: NO -c   (lowercase name!)
htpasswd /etc/squid/passwd client2

# same in one line, e.g. from a script (-b = password on the command line)
htpasswd -b /etc/squid/passwd client2 'An0ther-Pass-77'

# change a password: run the same command again for that user
htpasswd -b /etc/squid/passwd proxyuser 'New-Pass-2027'

# remove a user
htpasswd -D /etc/squid/passwd client2

# no restart needed: Squid re-reads the file when it changes
```

### B3 · Write /etc/squid/squid.conf

**generate squid.conf**

```bash
SUBNETS=(
  # prefix first last http-port
  "203.0.113 1 254 3128"
  "198.51.100 1 254 3133"
)
{
  cat <<'EOF'
auth_param basic program /usr/lib/squid/basic_ncsa_auth /etc/squid/passwd
auth_param basic realm proxy
auth_param basic credentialsttl 2 hours
acl auth proxy_auth REQUIRED
acl SSL_ports port 443
acl Safe_ports port 80 443 1025-65535
EOF
  for s in "${SUBNETS[@]}"; do set -- $s
    echo "http_port $4"
    echo "acl proxy_ips localip $1.$2-$1.$3"
    echo "acl net_$4 localip $1.$2-$1.$3"
    echo "acl port_$4 localport $4"
  done
  cat <<'EOF'
http_access deny !Safe_ports
http_access deny CONNECT !SSL_ports
http_access deny !proxy_ips
EOF
  for s in "${SUBNETS[@]}"; do set -- $s
    echo "http_access deny port_$4 !net_$4"
  done
  cat <<'EOF'
http_access allow auth
http_access deny all

forwarded_for delete
via off
cache deny all
max_filedescriptors 65535
access_log daemon:/var/log/squid/access.log squid
EOF
  for s in "${SUBNETS[@]}"; do set -- $s
    for i in $(seq "$2" "$3"); do
      ip="$1.$i"; n="ip_${ip//./_}"
      echo "acl $n localip $ip"
      echo "tcp_outgoing_address $ip $n"
    done
  done
} > /etc/squid/squid.conf
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `auth_param basic program … basic_ncsa_auth /etc/squid/passwd` | Checks usernames and passwords against the htpasswd file. |
| `credentialsttl 2 hours` | Squid remembers a successful login for 2 hours instead of checking each request. |
| `acl auth proxy_auth REQUIRED` | Defines “logged in”. Without a login, Squid answers 407. |
| `Safe_ports / SSL_ports` | Only web ports are allowed. HTTPS (CONNECT) only to 443. Mail ports like 25 and 587 are blocked. |
| `http_port 3128` | One listening port per subnet. |
| `acl proxy_ips localip … + deny !proxy_ips` | Refuses connections to the server's main IP, so it is never used as a proxy. |
| `deny port_3128 !net_3128` | Each port only works for its own subnet's IPs. |
| `forwarded_for delete, via off` | Removes headers that would reveal the client's IP or that a proxy is in use. |
| `cache deny all` | No caching: every request goes straight out from the proxy IP. |
| `acl ip_X localip X + tcp_outgoing_address X ip_X` | Whoever connects to IP X goes out from IP X. One pair of lines per IP. |

> **When to use:** When you build a new server or add a subnet. Apply it with B4.

### B4 · Start it, and start it on every boot

```bash
mkdir -p /etc/systemd/system/squid.service.d
cat > /etc/systemd/system/squid.service.d/override.conf <<'EOF'
[Service]
LimitNOFILE=1048576
EOF
systemctl daemon-reload
squid -k parse 2>&1 | grep -iE 'error|fatal' || echo "config OK"
systemctl enable squid
systemctl restart squid
ss -ltnH | grep -E ':(3128|3133) '
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `LimitNOFILE` | Same as Dante: lets Squid keep many connections open. |
| `squid -k parse` | Checks the config for mistakes without stopping anything. |
| `systemctl restart squid` | Needed the first time. Later config changes use `squid -k reconfigure`, which applies the change without dropping connections. |
| `systemctl enable` | Starts Squid on every boot. |

> **When to use:** After B3, and for every config change (then use reconfigure, not restart).

### B5 · Test from another machine

```bash
curl -s --max-time 15 -x http://203.0.113.1:3128 \
     --proxy-user 'proxyuser:YOUR_PASSWORD' https://api.ipify.org; echo
# prints 203.0.113.1
curl -s -o /dev/null -w '%{http_code}\n' -x http://203.0.113.1:3128 http://example.com
# prints 407 — no login, no proxy
```

**Why these commands**

| Command / setting | What it does and why |
|---|---|
| `-x http://IP:3128` | Uses that IP as an HTTP proxy. HTTPS sites go through the same port. |
| `no --proxy-user → 407` | Shows the proxy isn't open to everyone. |

> **When to use:** After setup and after every change.

*Option C · recommended*

## Both together — one script

Does Step 1, Option A and Option B in one run, with the same username and password for both protocols. It asks for the password while it runs, so the password is never saved in the script or the shell history. Run it with `socks`, `http` or `both`.

- **1 user** — Linux user for SOCKS5, lowercase htpasswd entry for HTTP, same password.
- **2 ports / subnet** — SOCKS5 and HTTP on separate ports, each IP exits as itself.

1. **check_ips** — Stops if any IP isn't bound by network-ips.sh yet
2. **backup + tune** — Backup folder and kernel limits
3. **setup_socks** — Dante, Linux user, danted.conf
4. **setup_http** — Squid, htpasswd user, squid.conf

**setup-proxies.sh**

```bash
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
```

### Run it

```bash
nano setup-proxies.sh          # paste the script, set IFACE, PROXY_USER and SUBNETS
chmod +x setup-proxies.sh
sudo ./setup-proxies.sh both   # or: socks  /  http
```

Proxy list format to hand out:

**proxy list**

```text
203.0.113.1   3129   proxyuser   PASSWORD   SOCKS5
203.0.113.1   3128   proxyuser   PASSWORD   HTTP/HTTPS
```

## Test every proxy before handing them out

Run this from a different Linux machine, never from the proxy server itself. Every line should exit from its own IP; it prints only failures and a total.

**test-proxies.sh**

```bash
#!/usr/bin/env bash
# test-proxies.sh — checks every proxy; run it from a different machine
P='proxyuser:YOUR_PASSWORD'
SUBNETS=("203.0.113 1 254 3129 3128" "198.51.100 1 254 3134 3133")
ok=0; bad=0
for s in "${SUBNETS[@]}"; do set -- $s
  for i in $(seq "$2" "$3"); do ip="$1.$i"
    r=$(curl -s --max-time 10 --socks5-hostname "$ip:$4" --proxy-user "$P" https://api.ipify.org)
    [ "$r" = "$ip" ] && ok=$((ok+1)) || { bad=$((bad+1)); echo "SOCKS5 FAIL $ip:$4 -> '$r'"; }
    r=$(curl -s --max-time 10 -x "http://$ip:$5" --proxy-user "$P" https://api.ipify.org)
    [ "$r" = "$ip" ] && ok=$((ok+1)) || { bad=$((bad+1)); echo "HTTP   FAIL $ip:$5 -> '$r'"; }
  done
done
echo "OK=$ok FAIL=$bad"
```

| Check | Expected |
|---|---|
| No login on HTTP | `407` |
| No login on SOCKS5 | connection refused by the proxy |
| IP on another subnet's port | `403` / refused |
| Server's main IP | `403` / refused |
| With login | prints the proxy's own IP |

## Operate

### Users

```bash
# add or change a user — both protocols
useradd -M -s /usr/sbin/nologin newuser && passwd newuser   # SOCKS5 (system user)
htpasswd /etc/squid/passwd newuser                          # HTTP (lowercase name!)
sed -i 's/^  user: .*/  user: proxyuser, newuser/' /etc/danted.conf && systemctl restart danted
# Squid re-reads /etc/squid/passwd by itself: no restart needed

# remove a user
userdel newuser
htpasswd -D /etc/squid/passwd newuser
```

### Day to day

```bash
systemctl status danted squid --no-pager
journalctl -u danted -n 50 --no-pager                 # SOCKS5 errors
tail -f /var/log/squid/access.log                     # HTTP requests (user + status)
ss -tnH state established | awk '{print $3}' | awk -F: '{print $NF}' | sort | uniq -c | sort -rn | head
squid -k reconfigure     # apply squid.conf changes without dropping connections
systemctl restart danted # drops open SOCKS5 sessions: do it in a quiet hour
```

### Roll back

```bash
systemctl disable --now danted          # SOCKS5 off, HTTP untouched
systemctl disable --now squid           # HTTP off, SOCKS5 untouched
cp -a /root/proxy-backup-YYYYMMDD-HHMM/squid /etc/   # restore old Squid config
```

> **Security checklist:** a long unique password per customer · never run an open proxy (always test the 407) · keep mail ports blocked · fail2ban on SSH · share proxy lists privately, they contain the password.

## Troubleshoot

| Symptom | Cause and fix |
|---|---|
| HTTP returns 407 with the right password | Squid lowercased the username (casesensitive off). Add the user to /etc/squid/passwd in lowercase. |
| HTTP returns 403 | IP used on another subnet's port, the server's main IP, or a blocked port (CONNECT only to 443; 25/465/587 never). |
| SOCKS5: authentication failed | Wrong password, or the user isn't in the socks pass rule's user: line. Check with journalctl -u danted. |
| danted fails after reboot: cannot bind | The IPs weren't bound yet. /etc/network-ips.sh runs from cron every minute; Restart=on-failure retries Dante every 5 s until they are. Check the cron line and that the subnet is in the script. |
| Exit IP is the server's main IP | Missing external line (Dante) or tcp_outgoing_address line (Squid) for that IP. Regenerate the config. |
| Too many open files | Raise LimitNOFILE in the service override and max_filedescriptors in squid.conf, then restart. |
| SOCKS5 sessions drop every few hours | Look for a cron line that restarts danted (crontab -l). Remove it unless you need it. |
| Abuse report: mail logins from a proxy IP | Someone used the proxy for SMTP/IMAP. Keep the 25/465/587 blocks; add 110/143/993/995 if needed. |
