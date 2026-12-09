#!/bin/bash
# Restrict outbound traffic from the Dev Container to an allowlist
# (ADR-0014, docs/design/infrastructure.md "Dev Container").
# Runs as root on every container start (postStartCommand). The vscode
# user may run only this script through sudo.
set -euo pipefail
IFS=$'\n\t'

# Hosts allowed by name. Their addresses are resolved once, when this
# script runs. GitHub's own ranges come from its meta API below.
# A required host that does not resolve stops the script.
ALLOWED_DOMAINS=(
    # GitHub content served outside the meta ranges
    objects.githubusercontent.com
    codeload.github.com
    raw.githubusercontent.com
    # npm (OpenAPI lint, Claude Code updates)
    registry.npmjs.org
    # Claude Code: API, login
    api.anthropic.com
    claude.ai
    platform.claude.com
    console.anthropic.com
    # VS Code extensions
    marketplace.visualstudio.com
    vscode.blob.core.windows.net
    update.code.visualstudio.com
    swiftlang.gallerycdn.vsassets.io
    anthropic.gallerycdn.vsassets.io
)

# Hosts that are nice to have (telemetry). One that does not resolve is
# skipped with a warning, so that a DNS change there does not stop the
# container from starting.
OPTIONAL_DOMAINS=(
    sentry.io
)

# Keep Docker's embedded DNS (127.0.0.11) working: its NAT rules live in
# this container's netfilter tables and would be lost by the flush.
docker_dns_rules=$(iptables-save -t nat | grep "127\.0\.0\.11" || true)

iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X
iptables -t mangle -F
iptables -t mangle -X
ipset destroy allowed-domains 2>/dev/null || true

if [ -n "$docker_dns_rules" ]; then
    iptables -t nat -N DOCKER_OUTPUT 2>/dev/null || true
    iptables -t nat -N DOCKER_POSTROUTING 2>/dev/null || true
    printf '%s\n' "$docker_dns_rules" | xargs -L 1 iptables -t nat
fi

# Traffic needed before the allowlist is built: DNS and loopback.
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
iptables -A OUTPUT -p tcp --dport 53 -j ACCEPT
iptables -A INPUT -p udp --sport 53 -j ACCEPT
iptables -A INPUT -p tcp --sport 53 -j ACCEPT
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT

ipset create allowed-domains hash:net

echo "Fetching GitHub IP ranges"
gh_meta=$(curl -fsS --max-time 30 https://api.github.com/meta)
if ! jq -e '.web and .api and .git' >/dev/null <<<"$gh_meta"; then
    echo "ERROR: GitHub meta response is missing ranges" >&2
    exit 1
fi
while read -r cidr; do
    if [[ ! "$cidr" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]]; then
        echo "ERROR: invalid CIDR from GitHub meta: $cidr" >&2
        exit 1
    fi
    ipset add allowed-domains "$cidr" -exist
done < <(jq -r '(.web + .api + .git)[]' <<<"$gh_meta" | grep -v ':' | aggregate -q)

# Prints the IPv4 addresses of a host, one per line (CNAMEs are dropped).
resolve() {
    dig +short A "$1" | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || true
}

add_ips() {
    local ip
    while read -r ip; do
        ipset add allowed-domains "$ip" -exist
    done <<<"$1"
}

for domain in "${ALLOWED_DOMAINS[@]}"; do
    echo "Resolving $domain"
    ips=$(resolve "$domain")
    if [ -z "$ips" ]; then
        echo "ERROR: failed to resolve $domain" >&2
        exit 1
    fi
    add_ips "$ips"
done

for domain in "${OPTIONAL_DOMAINS[@]}"; do
    echo "Resolving $domain (optional)"
    ips=$(resolve "$domain")
    if [ -z "$ips" ]; then
        echo "WARNING: failed to resolve $domain; skipping" >&2
        continue
    fi
    add_ips "$ips"
done

# The Docker host network (for example host.docker.internal).
host_ip=$(ip route | awk '/^default/ { print $3; exit }')
if [ -z "$host_ip" ]; then
    echo "ERROR: failed to detect the host IP" >&2
    exit 1
fi
host_network=$(sed 's/\.[0-9]*$/.0\/24/' <<<"$host_ip")
iptables -A INPUT -s "$host_network" -j ACCEPT
iptables -A OUTPUT -d "$host_network" -j ACCEPT

iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m set --match-set allowed-domains dst -j ACCEPT
# Reject rather than drop so that blocked requests fail fast.
iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

# IPv6 is not allowlisted: block it entirely.
if command -v ip6tables >/dev/null && ip6tables -L >/dev/null 2>&1; then
    ip6tables -F
    ip6tables -X
    ip6tables -A INPUT -i lo -j ACCEPT
    ip6tables -A OUTPUT -o lo -j ACCEPT
    ip6tables -P INPUT DROP
    ip6tables -P FORWARD DROP
    ip6tables -P OUTPUT DROP
fi

echo "Verifying the firewall"
if curl -fsS --max-time 5 https://example.com >/dev/null 2>&1; then
    echo "ERROR: https://example.com is reachable" >&2
    exit 1
fi
if ! curl -fsS --max-time 5 https://api.github.com/zen >/dev/null; then
    echo "ERROR: https://api.github.com is not reachable" >&2
    exit 1
fi
echo "Firewall configured"
