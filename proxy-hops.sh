#!/bin/sh
# Writes how the visitor's address, scheme and port are found, from PROXY_HOPS: the number of reverse proxies in
# front of this one. Each of them appends the address it saw to X-Forwarded-For, so the visitor is the entry that
# many places from the right. Whatever a visitor sent themselves stands further left and is never read.
set -eu

hops="${PROXY_HOPS:-0}"
case "$hops" in
  '' | *[!0-9]*)
    echo "PROXY_HOPS must be the number of reverse proxies in front of this one (0 for none), not '$hops'" >&2
    exit 1
    ;;
esac
hops=$(echo "$hops" | sed 's/^0*//')
hops=${hops:-0}
out=/etc/nginx/proxy-hops.conf

if [ "$hops" -eq 0 ]; then
  cat >"$out" <<'EOF'
map "" $client_address { default $remote_addr; }
map "" $client_proto { default $scheme; }
map "" $client_port { default $server_port; }
EOF
else
  # With fewer entries than hops, the nearest proxy is taken: never an address a visitor wrote.
  cat >"$out" <<EOF
map \$http_x_forwarded_for \$client_address {
  "~^(?:.*,)?\\s*([^,\\s]+)\\s*(?:,[^,]*){$((hops - 1))}\$" \$1;
  default \$remote_addr;
}
map \$http_x_forwarded_proto \$client_proto {
  "~(?:^|,)\\s*(https?)\\s*\$" \$1;
  default \$scheme;
}
map \$http_x_forwarded_port \$client_port {
  "~(?:^|,)\\s*([0-9]+)\\s*\$" \$1;
  default \$server_port;
}
EOF
fi
echo "proxy-hops: reverse proxies in front of this one: $hops"
