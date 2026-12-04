#!/usr/bin/env bash
# scripts/ceremony-lib.sh: the bootstrap ceremony's shared helpers. Source
# after common.sh, do not execute. See docs/bootstrap-ceremony.md.
#
# Two key sets: "seal" (vault-s unseal keys, Shamir) and "vault" (the
# cluster's recovery keys). Each is either "plaintext" (today's 1-of-1 key in
# .secrets/vault/<set>-init.json) or "ceremony" (PGP-encrypted shares in
# .secrets/ceremony/<set>/, one per custodian, no plaintext anywhere).
#
# A decrypted share only ever lives in a shell variable: it is piped to curl
# with printf (a builtin), never passed in argv, never printed.

VDNC_CEREMONY_DIR=${VDNC_CEREMONY_DIR:-$VDNC_ROOT/.secrets/ceremony}
VDNC_CUSTODIAN_DIR=${VDNC_CUSTODIAN_DIR:-$VDNC_ROOT/.secrets/custodians}
VDNC_BACKUP_ROOT=${VDNC_BACKUP_ROOT:-$VDNC_ROOT/backups}
# vault-s's seal mode (shamir or softhsm): docs/bootstrap-hsm.md.
# shellcheck source=scripts/hsm-lib.sh
source "$VDNC_ROOT/scripts/hsm-lib.sh"

ceremony_switch() { printf '%s' "${VDNC_CEREMONY:-$(vdnc_conf VDNC_CEREMONY)}"; }
ceremony_threshold() { printf '%s' "${VDNC_CEREMONY_THRESHOLD:-$(vdnc_conf VDNC_CEREMONY_THRESHOLD)}"; }

ceremony_key_field() {
  case "$1" in
  seal) echo unseal_keys_b64 ;;
  vault) echo recovery_keys_b64 ;;
  *)
    echo "Unknown key set: $1 (seal|vault)" >&2
    return 64
    ;;
  esac
}

# The rekey API of a set: Shamir unseal keys, or recovery keys (the cluster,
# and vault-s on SoftHSM).
ceremony_api() { if [ "$1" = seal ] && [ "$(seal_mode)" != softhsm ]; then echo sys/rekey; else echo sys/rekey-recovery-key; fi; }

# Point VAULT_ADDR at the node that owns a set.
ceremony_node() { if [ "$1" = seal ]; then vault_node "$VDNC_SEAL_NODE"; else vault_cluster; fi; }

# Vault 2.2 authenticates rekey and generate-root: the set's scoped token
# (seal-admin on vault-s, operator on the cluster) plus the key shares.
ceremony_token_name() { if [ "$1" = seal ]; then echo seal-admin; else echo operator; fi; }
ceremony_auth() { vault_token "$(ceremony_token_name "$1")"; }

# plaintext | ceremony | none (not initialized here) | mixed (both: a bug)
ceremony_state() {
  local set=$1 field plain=no split=no
  field=$(ceremony_key_field "$set") || return
  jq -e --arg f "$field" 'has($f)' "$VDNC_STATE/$set-init.json" >/dev/null 2>&1 && plain=yes
  [ -s "$VDNC_CEREMONY_DIR/$set/manifest.json" ] && split=yes
  case "$plain$split" in
  yesno) echo plaintext ;;
  noyes) echo ceremony ;;
  nono) echo none ;;
  *) echo mixed ;;
  esac
}

# The switch may never be off while a key set is split: refuse instead of
# guessing which key to use. The seal mode must agree with vault-s too.
ceremony_guard() {
  local set st
  seal_guard || return 1
  for set in seal vault; do
    st=$(ceremony_state "$set")
    if [ "$st" = mixed ]; then
      echo "ceremony: the $set key set is both plaintext and split. Stop and run make ceremony-status." >&2
      return 1
    fi
    if [ "$st" = ceremony ] && [ "$(ceremony_switch)" != on ]; then
      echo "ceremony: the $set keys are split across custodians but VDNC_CEREMONY is '$(ceremony_switch)'. Set VDNC_CEREMONY=on in .env." >&2
      return 1
    fi
  done
}

ceremony_require_on() {
  [ "$(ceremony_switch)" = on ] || {
    echo "ceremony mode is off (VDNC_CEREMONY=on in .env enables it)." >&2
    return 1
  }
}

# ── Custodians ────────────────────────────────────────────────────────────────
# .secrets/custodians/fingerprints: "<name> <fingerprint>" per line. Line
# order is share order: share 1 goes to the first name.

custodian_valid_name() { [[ "$1" =~ ^[a-z][a-z0-9_-]{1,31}$ ]]; }
# No fingerprints file yet (before the first pin) is an empty list, not an
# error: under set -e a failing awk would end the caller without a word.
custodian_names() { awk 'NF == 2 {print $1}' "$VDNC_CUSTODIAN_DIR/fingerprints" 2>/dev/null || true; }
custodian_pinned() { awk -v n="$1" '$1 == n {print $2}' "$VDNC_CUSTODIAN_DIR/fingerprints" 2>/dev/null || true; }

# The real terminal device for pinentry. Not `tty`: stdin may be a pipe, and
# on macOS `tty </dev/tty` answers "/dev/tty", which the gpg-agent daemon
# (no controlling terminal) cannot open ("Device not configured").
custodian_tty() {
  local t
  t=$(ps -o tty= -p $$ 2>/dev/null | tr -d ' ')
  case "$t" in "" | "?" | "??") ;; *) printf '/dev/%s' "$t" ;; esac
}

# gpg in one custodian's own GNUPGHOME. GnuPG refuses agent sockets on paths
# this long, so it runs through a short symlink in $TMPDIR. The agent is
# stopped afterwards: no passphrase stays cached.
custodian_gpg() {
  local name=$1 link rc=0
  shift
  link=$(mktemp -u "${TMPDIR:-/tmp}/vg.XXXXXX")
  ln -s "$VDNC_CUSTODIAN_DIR/$name/gnupg" "$link"
  GPG_TTY=$(custodian_tty) GNUPGHOME="$link" gpg "$@" || rc=$?
  GNUPGHOME="$link" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
  rm -f "$link"
  return "$rc"
}

custodian_has_secret() {
  [ -d "$VDNC_CUSTODIAN_DIR/$1/gnupg" ] &&
    custodian_gpg "$1" --batch --list-secret-keys --with-colons 2>/dev/null | grep -c '^sec' >/dev/null
}

# Fingerprint of a base64 public key file, read without importing it.
pubkey_fingerprint() {
  base64 -d <"$1" | gpg --batch --show-keys --with-colons 2>/dev/null |
    awk -F: '$1 == "fpr" {print tolower($10); exit}'
}

# Every pinned custodian's public key file still has its pinned fingerprint.
custodian_check_all() {
  local name pinned have n=0 bad=0
  for name in $(custodian_names); do
    n=$((n + 1))
    pinned=$(custodian_pinned "$name")
    have=$(pubkey_fingerprint "$VDNC_CUSTODIAN_DIR/$name/public.b64" 2>/dev/null || true)
    if [ "$have" != "$pinned" ]; then
      echo "custodian $name: public key does not match its pinned fingerprint (${pinned:0:16}). Refusing." >&2
      bad=1
    fi
  done
  [ "$n" -ge "$(ceremony_threshold)" ] || {
    echo "ceremony: $n custodian(s) pinned, threshold is $(ceremony_threshold)." >&2
    return 1
  }
  return "$bad"
}

# RSA 4096 with an encryption subkey; key generation asks pinentry for the
# passphrase (never argv or a file). --no-protection exists for the
# rehearsal's synthetic custodians only.
custodian_genkey() {
  local name=$1 protect=${2:-} home="$VDNC_CUSTODIAN_DIR/$1/gnupg" fpr
  custodian_valid_name "$name" || {
    echo "custodian: invalid name '$name'" >&2
    return 64
  }
  if [ -e "$home" ]; then
    custodian_has_secret "$name" && {
      echo "custodian $name already has a key in ${home#"$VDNC_ROOT"/}; refusing to replace it." >&2
      return 1
    }
    rm -rf "$home" # a keygen that failed earlier: nothing to keep
  fi
  mkdir -p "$home"
  chmod 700 "$VDNC_CUSTODIAN_DIR" "$VDNC_CUSTODIAN_DIR/$name" "$home"
  {
    echo "Key-Type: RSA"
    echo "Key-Length: 4096"
    echo "Key-Usage: cert,sign"
    echo "Subkey-Type: RSA"
    echo "Subkey-Length: 4096"
    echo "Subkey-Usage: encrypt"
    echo "Name-Real: $name"
    echo "Name-Comment: vault_dance stand-in"
    echo "Name-Email: $name@custodian.vdnc.localhost"
    echo "Expire-Date: 0"
    [ "$protect" = --no-protection ] && echo "%no-protection"
    echo "%commit"
  } | custodian_gpg "$name" --batch --gen-key || {
    rm -rf "$home"
    echo "custodian $name: key generation failed (gpg's reason above); nothing was kept" >&2
    return 1
  }
  fpr=$(custodian_gpg "$name" --batch --list-secret-keys --with-colons | awk -F: '$1 == "fpr" {print $10; exit}')
  custodian_gpg "$name" --batch --export "$fpr" | base64 | tr -d '\n' >"$VDNC_CUSTODIAN_DIR/$name/public.b64"
  cp "$home/openpgp-revocs.d/$fpr.rev" "$VDNC_CUSTODIAN_DIR/$name/revocation.rev"
  chmod 600 "$VDNC_CUSTODIAN_DIR/$name/public.b64" "$VDNC_CUSTODIAN_DIR/$name/revocation.rev"
}

# Proof of possession, then pin. A random challenge is encrypted to the key
# file; the custodian decrypts it (locally, or on their own machine and types
# its fingerprint). Only a key that has proven this receives a share.
custodian_intake() {
  local name=$1 pub="$VDNC_CUSTODIAN_DIR/$1/public.b64" fpr pinned tmp challenge answer
  [ -s "$pub" ] || {
    echo "custodian $name: no public key at ${pub#"$VDNC_ROOT"/}" >&2
    return 1
  }
  fpr=$(pubkey_fingerprint "$pub")
  [ -n "$fpr" ] || {
    echo "custodian $name: ${pub#"$VDNC_ROOT"/} is not a PGP public key (base64 of a binary export)" >&2
    return 1
  }
  base64 -d <"$pub" | gpg --batch --show-keys --with-colons 2>/dev/null | awk -F: '$1 == "sub" || $1 == "pub" {print $12}' | grep -c e >/dev/null || {
    echo "custodian $name: the key has no encryption subkey" >&2
    return 1
  }
  pinned=$(custodian_pinned "$name")
  [ -z "$pinned" ] || [ "$pinned" = "$fpr" ] || {
    echo "custodian $name is pinned to ${pinned:0:16}, this key is ${fpr:0:16}. A handover removes the old line first." >&2
    return 1
  }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/vp.XXXXXX")
  challenge=$(openssl rand -base64 32)
  base64 -d <"$pub" >"$tmp/key.gpg"
  printf '%s' "$challenge" | GNUPGHOME="$tmp" gpg --batch --quiet --trust-model always \
    --recipient-file "$tmp/key.gpg" --encrypt --output "$tmp/challenge.gpg" 2>/dev/null
  GNUPGHOME="$tmp" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
  if custodian_has_secret "$name"; then
    echo "custodian $name: decrypt the challenge (your passphrase)" >&2
    answer=$(custodian_gpg "$name" --quiet --decrypt "$tmp/challenge.gpg" 2>/dev/null | shasum -a 256 | cut -c1-16) || answer=""
  else
    cp "$tmp/challenge.gpg" "$VDNC_CUSTODIAN_DIR/$name/challenge.gpg"
    echo "custodian $name: decrypt ${VDNC_CUSTODIAN_DIR#"$VDNC_ROOT"/}/$name/challenge.gpg on your own machine with" >&2
    echo "  gpg -dq challenge.gpg | shasum -a 256 | cut -c1-16" >&2
    read -r -p "and type the 16 characters: " answer </dev/tty
  fi
  rm -rf "$tmp"
  [ "$answer" = "$(printf '%s' "$challenge" | shasum -a 256 | cut -c1-16)" ] || {
    unset challenge
    echo "custodian $name: proof of possession FAILED; nothing pinned" >&2
    return 1
  }
  unset challenge
  if [ -z "$pinned" ]; then
    printf '%s %s\n' "$name" "$fpr" >>"$VDNC_CUSTODIAN_DIR/fingerprints"
    chmod 600 "$VDNC_CUSTODIAN_DIR/fingerprints"
  fi
  echo "custodian $name: proof of possession passed; pinned ${fpr:0:16}" >&2
}

# ── Shares ────────────────────────────────────────────────────────────────────

# A share is hex or base64 of 32 bytes (1-of-1) or 33 (split). Checking the
# shape also keeps it safe to place inside a JSON string.
share_valid() {
  local s=$1 n
  if [[ "$s" =~ ^[0-9a-f]+$ ]]; then
    n=$((${#s} / 2))
  elif [[ "$s" =~ ^[A-Za-z0-9+/]+=*$ ]]; then
    n=$(printf '%s' "$s" | base64 -d 2>/dev/null | wc -c | tr -d ' ')
  else
    return 1
  fi
  [ "$n" = 32 ] || [ "$n" = 33 ]
}

# Print one custodian's decrypted share of a set (for capture in a variable).
# <dir> is the set's folder (committed or pending).
share_decrypt() { # <dir> <name>
  local file="$1/$2.share.b64" s
  if custodian_has_secret "$2"; then
    [ -s "$file" ] || {
      echo "custodian $2 holds no share in ${1#"$VDNC_ROOT"/}" >&2
      return 1
    }
    echo "custodian $2: decrypting your share" >&2
    s=$(base64 -d <"$file" | custodian_gpg "$2" --quiet --decrypt 2>/dev/null) || {
      echo "custodian $2: could not decrypt the share (wrong passphrase or key)" >&2
      return 1
    }
  elif [ -z "${VDNC_NO_PROMPT:-}" ] && [ -r /dev/tty ]; then
    read -r -s -p "custodian $2: paste your decrypted share (hidden): " s </dev/tty
    echo >&2
  else
    echo "custodian $2 has no key on this machine and there is no terminal to type the share" >&2
    return 1
  fi
  s=$(printf '%s' "$s" | tr -d '[:space:]')
  share_valid "$s" || {
    echo "custodian $2: what decrypted is not a valid key share" >&2
    return 1
  }
  printf '%s' "$s"
}

# PUT/DELETE/GET to Vault, a JSON body on stdin for PUT/DELETE. The token,
# if any, goes in a header curl reads from a file descriptor, not argv (the
# process substitution must sit on curl's own command line to stay open).
vault_call() { # <method> <path>
  if [ -n "${VAULT_TOKEN:-}" ]; then
    curl -sS --fail-with-body --cacert "$VAULT_CACERT" -X "$1" -H @<(printf 'X-Vault-Token: %s\n' "$VAULT_TOKEN") \
      -H 'Content-Type: application/json' --data-binary @- "$VAULT_ADDR/v1/$2"
  else
    curl -sS --fail-with-body --cacert "$VAULT_CACERT" -X "$1" \
      -H 'Content-Type: application/json' --data-binary @- "$VAULT_ADDR/v1/$2"
  fi
}
vault_get() { # <path>
  if [ -n "${VAULT_TOKEN:-}" ]; then
    curl -sS --fail-with-body --cacert "$VAULT_CACERT" -H @<(printf 'X-Vault-Token: %s\n' "$VAULT_TOKEN") "$VAULT_ADDR/v1/$1"
  else
    curl -sS --fail-with-body --cacert "$VAULT_CACERT" "$VAULT_ADDR/v1/$1"
  fi
}

# Custodians in order: BY=a,b or, in a terminal, asked one by one.
# VDNC_NO_PROMPT=1 (the rehearsal) never asks anything.
ceremony_pick() { # <how many> <set dir>: prints names, one per line
  local need=$1 dir=$2 name picked=0
  if [ -n "${BY:-}" ]; then
    tr ',' '\n' <<<"$BY" | sed '/^$/d'
    return 0
  fi
  [ -z "${VDNC_NO_PROMPT:-}" ] && [ -r /dev/tty ] && [ -t 0 ] || {
    echo "ceremony: $need custodians are needed. Run in a terminal, or pass BY=name,name." >&2
    return 3
  }
  local holders
  holders=$(jq -r '[.custodians[].name] | join(", ")' "$dir/manifest.json" 2>/dev/null || custodian_names | paste -sd, - | sed 's/,/, /g')
  echo "$need of these custodians are needed, one name per line: $holders" >&2
  while [ "$picked" -lt "$need" ]; do
    read -r -p "custodian $((picked + 1)) of $need (name): " name </dev/tty
    custodian_valid_name "$name" || continue
    echo "$name"
    picked=$((picked + 1))
  done
}

# Feed custodians' shares to <path> one at a time until <done_jq> holds on
# the response. The last response is left in CEREMONY_LAST. Never prints a
# share.
CEREMONY_LAST=""
# CEREMONY_MIGRATE=1 adds "migrate": true (sys/unseal during a seal migration).
ceremony_submit() { # <set dir> <path> <nonce or ""> <need> <done_jq>
  local dir=$1 path=$2 nonce=$3 need=$4 done_jq=$5 name s names mig=""
  [ "${CEREMONY_MIGRATE:-}" = 1 ] && mig=',"migrate":true'
  names=$(ceremony_pick "$need" "$dir") || return
  for name in $names; do
    custodian_valid_name "$name" || {
      echo "ceremony: invalid custodian name '$name'" >&2
      return 64
    }
    s=$(share_decrypt "$dir" "$name") || return 1
    if [ -n "$nonce" ]; then
      CEREMONY_LAST=$(printf '{"key":"%s","nonce":"%s"}' "$s" "$nonce" | vault_call PUT "$path") || {
        unset s
        echo "ceremony: Vault refused $name's share: $(jq -r '.errors | join("; ")' <<<"$CEREMONY_LAST" 2>/dev/null)" >&2
        return 1
      }
    else
      CEREMONY_LAST=$(printf '{"key":"%s"%s}' "$s" "$mig" | vault_call PUT "$path") || {
        unset s
        echo "ceremony: Vault refused $name's share: $(jq -r '.errors | join("; ")' <<<"$CEREMONY_LAST" 2>/dev/null)" >&2
        return 1
      }
    fi
    unset s
    if jq -e "$done_jq" <<<"$CEREMONY_LAST" >/dev/null; then
      echo "ceremony: $name's share accepted: threshold reached" >&2
      return 0
    fi
    echo "ceremony: $name's share accepted ($(jq -r '"\(.progress) of \(.t // .required)"' <<<"$CEREMONY_LAST"))" >&2
  done
  echo "ceremony: not enough shares were given" >&2
  return 1
}

# Newest backup within <minutes> (default 24h) that holds the snapshot for
# this set.
ceremony_backup_gate() { # <set> [minutes]
  local snap dir min=${2:-1440}
  snap=$([ "$1" = seal ] && echo vault-s.snap || echo cluster.snap)
  # The newest complete one: make hsm-migrate's own *-hsm backup holds no
  # secrets.tgz and must not hide an older full backup.
  dir=$(find "$VDNC_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -mmin "-$min" 2>/dev/null | sort -r |
    while read -r d; do [ -s "$d/$snap" ] && [ -s "$d/secrets.tgz" ] && { echo "$d"; break; }; done || true)
  [ -n "$dir" ] || {
    echo "ceremony: no backup from the last $min minutes with $snap and secrets.tgz. Run make backup first: it is the way back." >&2
    return 1
  }
  echo "${dir#"$VDNC_ROOT"/}"
}
