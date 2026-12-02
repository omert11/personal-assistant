#!/usr/bin/env bash
# gws-login.sh — log gws into Gmail with narrow scopes on the Mac and push the token to the remote work container.
#
# Scopes are limited to gmail.readonly + gmail.compose on purpose: a token that carries cloud-platform
# falls under the Workspace "Google Cloud session control" policy and dies with invalid_rapt.
#
# Usage:
#   gws-login.sh            # Mac token valid and narrow -> push only; otherwise browser login, then push; verify both
#   gws-login.sh --login    # force a fresh browser login, then push
#   gws-login.sh --check    # only report token state on both sides
#
# Env:
#   GWS_REMOTE_HOST  ssh host of the remote server (default: diji-dev)
#   GWS_CONTAINER    podman container name (default: work)
set -euo pipefail

REMOTE_HOST="${GWS_REMOTE_HOST:-diji-dev}"
CONTAINER="${GWS_CONTAINER:-work}"
SCOPES="https://www.googleapis.com/auth/gmail.readonly,https://www.googleapis.com/auth/gmail.compose"

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
ok() { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m  ✗\033[0m %s\n' "$*" >&2; exit 1; }

# Reads `gws auth status` JSON on stdin; prints "valid|user|has_cloud_scope|error".
summarize_status() {
  python3 -c '
import json, sys
raw = sys.stdin.read()
start = raw.find("{")
if start < 0:
    print("false|-|-|no status output"); sys.exit()
d = json.loads(raw[start:])
scopes = d.get("scopes") or []
cloud = any("cloud-platform" in s for s in scopes)
print("%s|%s|%s|%s" % (str(d.get("token_valid", False)).lower(), d.get("user", "-"), str(cloud).lower(), d.get("token_error", "")))
'
}

remote() { ssh "$REMOTE_HOST" podman exec -i "$CONTAINER" bash -l; }

mac_status() { gws auth status 2>/dev/null | summarize_status || true; }
remote_status() { echo 'gws auth status 2>/dev/null' | remote | summarize_status || true; }

report() {
  local side="$1" line="$2" valid user cloud err
  IFS='|' read -r valid user cloud err <<<"$line"
  if [ "$valid" = "true" ]; then
    ok "$side: geçerli ($user)"
  else
    printf '\033[1;31m  ✗\033[0m %s: geçersiz %s\n' "$side" "${err:+($err)}"
  fi
  [ "$cloud" = "true" ] && printf '\033[1;33m  !\033[0m %s: token cloud-platform içeriyor; invalid_rapt ile düşer, login tekrarla\n' "$side"
  [ "$valid" = "true" ]
}

login() {
  say "Mac: tarayıcıda omer@diji.tech ile giriş (yalnız gmail.readonly + gmail.compose)"
  gws auth login --scopes "$SCOPES"
  local line valid cloud
  line=$(mac_status)
  IFS='|' read -r valid _ cloud _ <<<"$line"
  [ "$valid" = "true" ] || die "Mac: giriş sonrası token geçersiz"
  [ "$cloud" = "false" ] || die "Mac: token hâlâ cloud-platform içeriyor"
  ok "Mac: token geçerli, cloud-platform yok"
}

push() {
  say "Remote ($REMOTE_HOST/$CONTAINER): gws kontrolü"
  if ! echo 'command -v gws >/dev/null' | remote; then
    say "Remote: gws yok, kuruluyor"
    echo 'npm i -g --prefix "$HOME/.local" @googleworkspace/cli >/tmp/gws-install.log 2>&1' | remote \
      || die "Remote: gws kurulamadı (/tmp/gws-install.log)"
  fi
  say "Remote: token aktarılıyor"
  # \$HOME must expand inside the container, not on the ssh host.
  gws auth export --unmasked 2>/dev/null \
    | ssh "$REMOTE_HOST" "podman exec -i $CONTAINER sh -c 'umask 077; mkdir -p \"\$HOME/.config/gws\"; cat > \"\$HOME/.config/gws/credentials.json\"'" \
    || die "Remote: aktarım başarısız"
  report "Remote" "$(remote_status)" || die "Remote: token aktarıldı ama doğrulanamadı"
}

command -v gws >/dev/null || die "gws yok — brew install googleworkspace-cli"

mac_ready() {
  local valid cloud
  IFS='|' read -r valid _ cloud _ <<<"$(mac_status)"
  [ "$valid" = "true" ] && [ "$cloud" = "false" ]
}

case "${1:-}" in
  --check)
    say "Token durumu"
    report "Mac" "$(mac_status)" || true
    report "Remote" "$(remote_status)" || true
    ;;
  --login)
    login
    push
    say "Tamam"
    ;;
  "")
    if mac_ready; then
      ok "Mac: token geçerli, cloud-platform yok; giriş atlandı"
    else
      login
    fi
    push
    say "Tamam"
    ;;
  *)
    die "Bilinmeyen argüman: $1 (--login | --check)"
    ;;
esac
