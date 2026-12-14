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
