#!/bin/bash
#
# update-waf-ip.sh — replace the WAF IP allowlist of the arq_restore CDN.
#
# The distribution only serves requests from the addresses in its WAF IP set,
# which setup-cloudfront-cdn.sh fills with the public IP of the machine that
# ran it. Run this when the restore will happen from a different network, or
# when your ISP changes your address (symptom: restore -cdn fails with
# "CDN HTTP 403").
#
# Usage:
#   ADMIN_PROFILE=myadmin ./update-waf-ip.sh                  # allow this machine's current public IP
#   ADMIN_PROFILE=myadmin ALLOWED_CIDRS=203.0.113.7/32 ./update-waf-ip.sh
#   ADMIN_PROFILE=myadmin ALLOWED_CIDRS=203.0.113.7/32,198.51.100.0/24 ./update-waf-ip.sh
#
# The new list REPLACES the old one. PREFIX is read from KEY_DIR/cdn-config.env
# when present (environment variables override). Set DRY_RUN=1 to show the
# current and proposed lists without changing anything. Changes take effect
# within about a minute.

set -euo pipefail

ADMIN_PROFILE=${ADMIN_PROFILE:?set ADMIN_PROFILE to an AWS profile with WAFv2 permissions}
KEY_DIR=${KEY_DIR:-$HOME/.arq_restore_cdn}
CONFIG_FILE="$KEY_DIR/cdn-config.env"
ALLOWED_CIDRS=${ALLOWED_CIDRS:-auto}
DRY_RUN=${DRY_RUN:-0}

CDN_PREFIX=""
if [ -f "$CONFIG_FILE" ]; then
    CDN_PREFIX=$(grep '^CDN_PREFIX=' "$CONFIG_FILE" | cut -d= -f2- || true)
fi
PREFIX=${PREFIX:-${CDN_PREFIX:-arq-restore-cdn}}
IPSET_NAME="$PREFIX-ipset"

awsx() { aws --profile "$ADMIN_PROFILE" --output text "$@"; }

if [ "$ALLOWED_CIDRS" = "auto" ]; then
    ALLOWED_CIDRS="$(curl -s https://checkip.amazonaws.com)/32"
    echo "auto-detected public IP: $ALLOWED_CIDRS"
fi

IPSET_ID=$(awsx wafv2 list-ip-sets --scope CLOUDFRONT --region us-east-1 \
    --query "IPSets[?Name=='$IPSET_NAME'].Id | [0]")
if [ -z "$IPSET_ID" ] || [ "$IPSET_ID" = "None" ]; then
    echo "error: WAF IP set $IPSET_NAME not found (was the CDN set up with ENABLE_WAF=0?)" >&2
    exit 1
fi

CURRENT=$(awsx wafv2 get-ip-set --scope CLOUDFRONT --region us-east-1 \
    --name "$IPSET_NAME" --id "$IPSET_ID" --query 'IPSet.Addresses')
LOCK_TOKEN=$(awsx wafv2 get-ip-set --scope CLOUDFRONT --region us-east-1 \
    --name "$IPSET_NAME" --id "$IPSET_ID" --query 'LockToken')
echo "current allowlist: ${CURRENT:-(empty)}"
echo "new allowlist:     $ALLOWED_CIDRS"

if [ "$DRY_RUN" = "1" ]; then
    echo "DRY_RUN=1: no changes made"
    exit 0
fi

ADDR_JSON=$(python3 -c "import json,sys; print(json.dumps(sys.argv[1].split(',')))" "$ALLOWED_CIDRS")
awsx wafv2 update-ip-set --scope CLOUDFRONT --region us-east-1 \
    --name "$IPSET_NAME" --id "$IPSET_ID" --lock-token "$LOCK_TOKEN" \
    --addresses "$ADDR_JSON" >/dev/null
echo "WAF IP set $IPSET_NAME updated"

if [ -f "$CONFIG_FILE" ] && grep -q '^CDN_ALLOWED_CIDRS=' "$CONFIG_FILE"; then
    python3 - "$CONFIG_FILE" "$ALLOWED_CIDRS" <<'PY'
import sys
path, cidrs = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines()
lines = ["CDN_ALLOWED_CIDRS=" + cidrs if l.startswith("CDN_ALLOWED_CIDRS=") else l for l in lines]
open(path, "w").write("\n".join(lines) + "\n")
PY
    echo "recorded in $CONFIG_FILE"
fi
