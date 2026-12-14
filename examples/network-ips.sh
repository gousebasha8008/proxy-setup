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
