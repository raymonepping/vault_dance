#!/usr/bin/env bash
# scripts/drill.sh break-glass | evidence: "Murder on the Dance Floor".
#
#   break-glass  The cluster's recovery keys are split. Two custodians
#                (BY=name,name, or asked in the terminal) rebuild root with
#                make root-regen, root does one visible act (reads the audit
#                devices, writes a marker under kv/dance/drill/), and is
#                revoked. A record without secrets goes to
#                .secrets/ceremony/last-drill.json.
#   evidence     What the cluster's audit log holds about that drill: the
#                generate-root calls, every request made with that root
#                token (matched by the HMAC of its accessor), the revoke.
#                Read only; prints no token.
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"
record="$VDNC_CEREMONY_DIR/last-drill.json"
say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
pause() { if [ -t 0 ] && [ -z "${VDNC_NO_PROMPT:-}" ]; then read -r -p "  (enter) " _ </dev/tty; fi; }

break_glass() {
  local start root accessor hmac marker end
  ceremony_require_on
  [ "$(ceremony_state vault)" = ceremony ] || {
    echo "drill: the cluster's recovery keys are not split yet (make ceremony-rekey SET=vault)" >&2
    return 1
  }
  start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  say "1. Something went badly wrong. Nobody holds root; no single person can make one."
  echo "   Recovery keys: $(jq -r '"\(.threshold) of \(.shares)"' "$VDNC_CEREMONY_DIR/vault/manifest.json"), held by $(jq -r '[.custodians[].name] | join(", ")' "$VDNC_CEREMONY_DIR/vault/manifest.json")."
  pause
  say "2. Two custodians come together and rebuild root (generate-root with an OTP)."
  "$VDNC_ROOT/scripts/root-regen.sh" vault
  root="$VDNC_STATE/root-vault"
  vault_cluster
  accessor=$(VAULT_TOKEN=$(cat "$root") vault token lookup -format=json | jq -r .data.accessor)
  hmac=$(printf '{"input":"%s"}' "$accessor" | VAULT_TOKEN=$(cat "$root") vault_call PUT sys/audit-hash/file | jq -r .data.hash)
  pause
  say "3. Root does one thing, in the open."
  echo "   audit devices: $(VAULT_TOKEN=$(cat "$root") vault audit list -format=json | jq -r 'keys | join(", ")')"
  marker="dance/drill/$(date -u +%Y%m%dT%H%M%SZ)"
  VAULT_TOKEN=$(cat "$root") vault kv put -mount=kv "$marker" custodians="${BY:-asked in the terminal}" \
    reason="${REASON:-break-glass drill}" >/dev/null
  echo "   wrote kv/$marker"
  pause
  say "4. Root is revoked again."
  "$VDNC_ROOT/scripts/root-regen.sh" --revoke vault
  end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  jq -n --arg s "$start" --arg e "$end" --arg h "$hmac" --arg m "kv/$marker" --arg by "${BY:-}" \
    '{started: $s, ended: $e, root_accessor_hmac: $h, marker: $m, by: $by}' >"$record"
  say "Done. make drill-evidence shows what the audit log recorded."
}

evidence() {
  local hmac start node c
  [ -s "$record" ] || {
    echo "drill: no drill recorded yet (make drill-break-glass)" >&2
    return 1
  }
  hmac=$(jq -r .root_accessor_hmac "$record")
  start=$(jq -r .started "$record")
  echo "drill $(jq -r '"\(.started) to \(.ended), marker \(.marker)"' "$record")"
  printf '%-24s %-10s %-9s %-8s %-34s %s\n' TIME NODE TYPE OP PATH "WHO"
  for node in $VDNC_CLUSTER_NODES; do
    c=$(vault_container "$node")
    podman exec "$c" grep -h -E "sys/generate-root|$hmac" /vault/audit/vault-audit.log 2>/dev/null |
      jq -r --arg h "$hmac" --arg s "$start" --arg n "$node" '
        select(.time >= $s)
        | select((.request.path // "" | startswith("sys/generate-root")) or (.auth.accessor == $h))
        | [ .time[0:23], $n, .type, (.request.operation // "-"), (.request.path // "-"),
            (if .auth.accessor == $h then "the rebuilt root" else ((.auth.display_name // "-") + " " + ((.auth.policies // []) | join(","))) end)
            + (if .error then " ERROR: " + .error else "" end) ]
        | @tsv' 2>/dev/null || true
  done | sort | awk -F'\t' '{printf "%-24s %-10s %-9s %-8s %-34s %s\n", $1, $2, $3, $4, $5, $6}'
}

case "${1:-}" in
break-glass) break_glass ;;
evidence) evidence ;;
*)
  echo "Usage: drill.sh break-glass | evidence" >&2
  exit 64
  ;;
esac
