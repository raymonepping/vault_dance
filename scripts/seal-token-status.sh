#!/usr/bin/env bash
# scripts/seal-token-status.sh: each cluster node's own seal token, as vault-s
# sees it. Prints accessor fingerprints and TTLs, never a token. Exit 1 when
# any token is rejected, expires within a day, or was never renewed by its
# node although it is older than ten minutes (the node renews at start).
set -euo pipefail
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"

vault_node "$VDNC_SEAL_NODE"
vault_token seal-admin
bad=0
printf '%-8s %-10s %-10s %-12s %s\n' NODE ACCESSOR TTL RENEWED STATE
for node in $VDNC_CLUSTER_NODES; do
  file="$VDNC_STATE/seal/$node"
  if [ ! -s "$file" ]; then
    printf '%-8s %-10s %-10s %-12s %s\n' "$node" - - - "MISSING (make vault-bootstrap)"
    bad=1
    continue
  fi
  if info=$(vault token lookup -format=json "$(cat "$file")" 2>/dev/null); then
    ttl=$(jq -r '.data.ttl' <<<"$info")
    state="accepted ($(jq -r '.data.policies | join(",")' <<<"$info"))"
    renewed=$(jq -r '(.data.last_renewal_time // 0) | if . == 0 then "never" else (now - .) / 60 | floor | "\(.)m ago" end' <<<"$info")
    if [ "$renewed" = never ] && jq -e '(.data.issue_time | sub("\\.[0-9]+Z$"; "Z") | fromdate) < now - 600' <<<"$info" >/dev/null; then
      state="NEVER RENEWED by its node: make seal-policies, then make seal-token-rotate NODE=$node"
      bad=1
    fi
    printf '%-8s %-10s %-10s %-12s %s\n' "$node" \
      "$(fingerprint "$(jq -r '.data.accessor' <<<"$info")")" "${ttl}s" "$renewed" "$state"
    [ "$ttl" -gt 86400 ] || bad=1
  else
    printf '%-8s %-10s %-10s %-12s %s\n' "$node" - - - "REJECTED by vault-s (make seal-token-rotate NODE=$node)"
    bad=1
  fi
done
exit "$bad"
