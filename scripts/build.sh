#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT_DIR="${REPO_ROOT}/output"
TEMP_DIR="${REPO_ROOT}/tmp"
GITHUB_USER="WhisperOfTheSteppe"
REPO_NAME="ru-rules-dat"
BASE_URL="https://raw.githubusercontent.com/${GITHUB_USER}/${REPO_NAME}/release"

# Private subnets
PRIVATE_CIDRS=(
  "10.0.0.0/8"
  "172.16.0.0/12"
  "192.168.0.0/16"
  "127.0.0.0/8"
  "100.64.0.0/10"
  "169.254.0.0/16"
  "192.0.0.0/24"
  "192.0.2.0/24"
  "198.18.0.0/15"
  "198.51.100.0/24"
  "203.0.113.0/24"
  "224.0.0.0/4"
  "240.0.0.0/4"
  "255.255.255.255/32"
)

mkdir -p "$OUTPUT_DIR" "$TEMP_DIR"

echo "=== Step 1: Download RU IP ranges from ipdeny.com ==="
curl -fsSL -o "${TEMP_DIR}/ru-aggregated.zone" \
  "https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone"

RU_IP_COUNT=$(wc -l < "${TEMP_DIR}/ru-aggregated.zone")
echo "Downloaded ${RU_IP_COUNT} RU CIDR ranges"

echo "=== Step 2: Generate plain-text files ==="
# ru-ip.txt — merge the country zone with documented RIPE WHOIS supplements.
python3 - "${TEMP_DIR}/ru-aggregated.zone" "${REPO_ROOT}/data/ru-extra-cidrs.txt" "${OUTPUT_DIR}/ru-ip.txt" <<'PYSCRIPT'
import ipaddress
import sys
from pathlib import Path

networks = []
for filename in sys.argv[1:3]:
    for line in Path(filename).read_text().splitlines():
        cidr = line.split("#", 1)[0].strip()
        if cidr:
            networks.append(ipaddress.IPv4Network(cidr))

merged = ipaddress.collapse_addresses(networks)
Path(sys.argv[3]).write_text("".join(f"{network}\n" for network in merged))
PYSCRIPT

# ru-domains.txt — strip comments and empty lines
grep -v '^#' "${REPO_ROOT}/data/ru-direct-domains.txt" \
  | grep -v '^$' \
  | sed 's/[[:space:]]*$//' \
  > "${OUTPUT_DIR}/ru-domains.txt"

DOMAIN_COUNT=$(wc -l < "${OUTPUT_DIR}/ru-domains.txt")
echo "Processed ${DOMAIN_COUNT} domains"

echo "=== Step 3: Generate Shadowrocket formats ==="

# ru-ip-shadowrocket.list
awk '{print "IP-CIDR,"$0",no-resolve"}' "${OUTPUT_DIR}/ru-ip.txt" \
  > "${OUTPUT_DIR}/ru-ip-shadowrocket.list"

# ru-domains-shadowrocket.list
awk '{print "DOMAIN-SUFFIX,"$0}' "${OUTPUT_DIR}/ru-domains.txt" \
  > "${OUTPUT_DIR}/ru-domains-shadowrocket.list"

# private-ip-shadowrocket.list
{
  for cidr in "${PRIVATE_CIDRS[@]}"; do
    echo "IP-CIDR,${cidr},no-resolve"
  done
} > "${OUTPUT_DIR}/private-ip-shadowrocket.list"

# shadowrocket.conf — full config
cat > "${OUTPUT_DIR}/shadowrocket.conf" <<CONF
[General]
bypass-system = true
skip-proxy = 127.0.0.1, 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 100.64.0.0/10, localhost, *.local
bypass-tun = 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 224.0.0.0/4, 255.255.255.255/32
dns-server = 8.8.8.8, 8.8.4.4, 1.1.1.1

[Rule]
# Russian domains on non-.ru TLDs -> DIRECT
RULE-SET,${BASE_URL}/ru-domains-shadowrocket.list,DIRECT

# Russian TLDs -> DIRECT
DOMAIN-SUFFIX,ru,DIRECT
DOMAIN-SUFFIX,su,DIRECT
DOMAIN-SUFFIX,xn--p1ai,DIRECT

# Russian IPs -> DIRECT
RULE-SET,${BASE_URL}/ru-ip-shadowrocket.list,DIRECT

# Private subnets -> DIRECT
RULE-SET,${BASE_URL}/private-ip-shadowrocket.list,DIRECT

# Everything else -> PROXY
FINAL,PROXY
CONF

# shadowrocket-rdp.conf — same config + route to the tunnel host through the proxy (own devices only).
# Derived from shadowrocket.conf, so every change above reaches both files.
#  - bypass-tun: 10.0.0.0/8 minus the host, so only that one address enters the VPN tunnel
#  - first [Rule]: the host -> PROXY, above "Private subnets -> DIRECT" (which covers 10.0.0.0/8)
TUNNEL_HOST="10.9.0.3"
TEN_MINUS_HOST="10.0.0.0/13, 10.8.0.0/16, 10.9.0.0/31, 10.9.0.2/32, 10.9.0.4/30, 10.9.0.8/29, 10.9.0.16/28, 10.9.0.32/27, 10.9.0.64/26, 10.9.0.128/25, 10.9.1.0/24, 10.9.2.0/23, 10.9.4.0/22, 10.9.8.0/21, 10.9.16.0/20, 10.9.32.0/19, 10.9.64.0/18, 10.9.128.0/17, 10.10.0.0/15, 10.12.0.0/14, 10.16.0.0/12, 10.32.0.0/11, 10.64.0.0/10, 10.128.0.0/9"
awk -v host="${TUNNEL_HOST}" -v ten="${TEN_MINUS_HOST}" '
  /^bypass-tun = / { sub(/10\.0\.0\.0\/8/, ten) }
  { print }
  /^\[Rule\]$/ {
    print "# Tunnel host -> PROXY (must stay above Private subnets -> DIRECT)"
    print "IP-CIDR," host "/32,PROXY,no-resolve"
    print ""
  }
' "${OUTPUT_DIR}/shadowrocket.conf" > "${OUTPUT_DIR}/shadowrocket-rdp.conf"

# Fail the build instead of publishing a broken variant
grep -q "^IP-CIDR,${TUNNEL_HOST}/32,PROXY,no-resolve$" "${OUTPUT_DIR}/shadowrocket-rdp.conf"
grep -q "^bypass-tun = 10\.0\.0\.0/13, " "${OUTPUT_DIR}/shadowrocket-rdp.conf"
if grep -q "^bypass-tun = .*10\.0\.0\.0/8" "${OUTPUT_DIR}/shadowrocket-rdp.conf"; then
  echo "shadowrocket-rdp.conf: 10.0.0.0/8 still in bypass-tun" >&2; exit 1
fi

echo "Shadowrocket files generated"

echo "=== Step 4: Generate geoip.dat ==="
PYTHON_CMD="python3"
command -v python3 &> /dev/null || PYTHON_CMD="python"

$PYTHON_CMD "${REPO_ROOT}/scripts/generate_geoip_dat.py" \
  "${OUTPUT_DIR}/ru-ip.txt" \
  "${OUTPUT_DIR}/geoip.dat"

echo "=== Step 4b: Generate geosite.dat ==="
$PYTHON_CMD "${REPO_ROOT}/scripts/generate_geosite_dat.py" \
  "${OUTPUT_DIR}/ru-domains.txt" \
  "${OUTPUT_DIR}/geosite.dat"

echo "=== Step 5: Generate sing-box .srs rule-sets ==="
SINGBOX_CMD="sing-box"
if ! command -v sing-box &> /dev/null; then
  if [ -f "${REPO_ROOT}/scripts/sing-box.exe" ]; then
    SINGBOX_CMD="${REPO_ROOT}/scripts/sing-box.exe"
  elif [ -f "${REPO_ROOT}/scripts/sing-box" ]; then
    SINGBOX_CMD="${REPO_ROOT}/scripts/sing-box"
  fi
fi

# Build IP rule-set JSON
$PYTHON_CMD - "${OUTPUT_DIR}/ru-ip.txt" "${TEMP_DIR}/ru-ip.json" <<'PYSCRIPT'
import json, sys
infile, outfile = sys.argv[1], sys.argv[2]
cidrs = [line.strip() for line in open(infile) if line.strip()]
json.dump({'version': 2, 'rules': [{'ip_cidr': cidrs}]}, open(outfile, 'w'), indent=2)
print(f'IP rule-set: {len(cidrs)} CIDRs')
PYSCRIPT
$SINGBOX_CMD rule-set compile "${TEMP_DIR}/ru-ip.json" -o "${OUTPUT_DIR}/ru-ip.srs"

# Build domain rule-set JSON
$PYTHON_CMD - "${OUTPUT_DIR}/ru-domains.txt" "${TEMP_DIR}/ru-domains.json" <<'PYSCRIPT'
import json, sys
infile, outfile = sys.argv[1], sys.argv[2]
domains = [line.strip() for line in open(infile) if line.strip()]
json.dump({'version': 2, 'rules': [{'domain_suffix': domains}]}, open(outfile, 'w'), indent=2)
print(f'Domain rule-set: {len(domains)} domains')
PYSCRIPT
$SINGBOX_CMD rule-set compile "${TEMP_DIR}/ru-domains.json" -o "${OUTPUT_DIR}/ru-domains.srs"

echo "sing-box .srs files generated"

echo "=== Step 6: Summary ==="
echo "Output files:"
ls -lh "${OUTPUT_DIR}/"
echo ""
echo "Build complete!"
