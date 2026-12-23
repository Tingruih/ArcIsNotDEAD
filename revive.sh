#!/bin/bash
#
# Keep Arc 1.178.2 usable after its shutdown and restore Tab Sync.
# Arc.app itself is never modified.
#
# The refresh token is read from .env next to this script (see .env.example).
# Uses only tools that ship with macOS: curl, plutil, security.

set -euo pipefail

readonly VERSION="1.178.2"
readonly APP="/Applications/Arc.app"
readonly DOMAIN="company.thebrowser.Browser"
readonly SUPPORT="$HOME/Library/Application Support"
readonly ARC_DIR="$SUPPORT/Arc"
readonly AUTH_STATE="$ARC_DIR/StorableAuthState.json"
readonly SIDEBAR="$ARC_DIR/StorableSidebar.json"
readonly KEY_FILE="$ARC_DIR/StorableFirebaseEncryptionKey.json"
ENV_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.env"
readonly ENV_FILE
readonly FIREBASE_PLIST="$APP/Contents/Resources/GoogleService-Info.plist"

readonly OVERRIDES_KEY="transientFeatureFlagOverrides"
readonly OVERRIDES="arc-force-sign-out-enabled=false|arc-farewell-banner-enabled=false"
readonly TEST_ENV="ARC_E2E_TESTS"
readonly AGENT_LABEL="arc-revive.local-mode"
readonly AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
readonly KEYCHAIN_ACCOUNT="Arc_firebase_user"
readonly APPLE_EPOCH=978307200
readonly WATCH_SECONDS=300

usage() {
  cat <<'TEXT'
Usage: ./revive.sh <command>

  setup     Turn off the shutdown screen and banner, then restore sign-in and sync
            with the token in .env. Temporary credentials are cleaned up.
  status    Show the current state. Works offline and changes nothing.
  local     Use Arc with a local identity when you have no token. No sync.
            Run it once; it survives relaunching Arc and restarting the Mac.
  backup    Back up Arc data once Arc has quit.
  undo      Restore the shutdown flags and remove the local identity.

Put the token in .env next to this script; see .env.example.
TEXT
}

say() { printf '%s\n' "$*"; }
die() { printf '✗ %s\n' "$*" >&2; exit 1; }

confirm() {
  local answer=""
  printf '%s Type yes to continue: ' "$1"
  read -r answer || true
  [ "$answer" = "yes" ]
}

# ---- Arc app ----

app_version() { plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist" 2>/dev/null || true; }

arc_pid() { pgrep -f 'Arc\.app/Contents/MacOS/Arc$' | head -1 || true; }

wait_for_exit() {
  local quiet=0
  [ -z "$(arc_pid)" ] || say "Quit Arc with Cmd+Q (do not sign out). Waiting..."
  while [ "$quiet" -lt 3 ]; do # gone only after 1.5 s without a process
    if [ -n "$(arc_pid)" ]; then quiet=0; else quiet=$((quiet + 1)); fi
    sleep 0.5
  done
}

# ---- Shutdown flags: touch only these two and keep any other overrides ----

read_overrides() { defaults read "$DOMAIN" "$OVERRIDES_KEY" 2>/dev/null || true; }

other_overrides() {
  read_overrides | tr '|' '\n' |
    { grep -vE '^(arc-force-sign-out-enabled|arc-farewell-banner-enabled)=|^$' || true; } | paste -sd '|' -
}

flags_applied() {
  local current flag
  current="|$(read_overrides)|"
  for flag in ${OVERRIDES//|/ }; do
    case "$current" in *"|$flag|"*) ;; *) return 1 ;; esac
  done
}

apply_flags() {
  local others
  others="$(other_overrides)"
  defaults write "$DOMAIN" "$OVERRIDES_KEY" -string "${others:+$others|}$OVERRIDES"
}

remove_flags() {
  local others
  others="$(other_overrides)"
  if [ -n "$others" ]; then
    defaults write "$DOMAIN" "$OVERRIDES_KEY" -string "$others"
  elif [ -n "$(read_overrides)" ]; then
    defaults delete "$DOMAIN" "$OVERRIDES_KEY"
  fi
}

# ---- Local mode: Arc keeps a local identity only while it sees TEST_ENV=1 ----

# Set it for apps opened from now on, and again at every login through a LaunchAgent.
local_mode_on() {
  mkdir -p "$(dirname "$AGENT_PLIST")"
  cat >"$AGENT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$AGENT_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/launchctl</string>
    <string>setenv</string>
    <string>$TEST_ENV</string>
    <string>1</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
PLIST
  launchctl setenv "$TEST_ENV" 1
}

# A real account must not run in local mode: it replaces parts of Arc with test stand-ins.
local_mode_off() {
  rm -f "$AGENT_PLIST"
  launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
  launchctl unsetenv "$TEST_ENV"
}

# ---- Arc data ----

json_get() { # <file, or - for stdin> <key.path>; prints nothing when missing
  local value
  # plutil reports errors on stdout, so print its output only on success
  if value="$(plutil -extract "$2" raw -o - "$1" 2>/dev/null)"; then printf '%s' "$value"; fi
}

session_id() { json_get "$AUTH_STATE" session.user.id; }

session_kind() {
  case "$(session_id)" in
    "") echo none ;;
    local-*) echo local ;;
    *) echo account ;;
  esac
}

last_synced() { json_get "$SIDEBAR" firebaseSyncState.lastSyncedTimestamp; }

# Rewrite the session through a private temp file, then swap it in.
edit_session() { # remove | set <id> <name> <avatar url> <created at> [email]
  local tmp
  tmp="$(mktemp "$AUTH_STATE.XXXXXX")"
  cat "$AUTH_STATE" >"$tmp"
  if [ "$1" = remove ]; then
    plutil -remove session "$tmp"
  else
    plutil -replace session -dictionary "$tmp"
    plutil -insert session.finishedOnboarding -bool true "$tmp"
    plutil -insert session.wasExistingUser -bool true "$tmp"
    plutil -insert session.user -dictionary "$tmp"
    plutil -insert session.user.id -string "$2" "$tmp"
    plutil -insert session.user.name -string "$3" "$tmp"
    plutil -insert session.user.avatarUrl -string "$4" "$tmp"
    plutil -insert session.user.createdAt -float "$5" "$tmp"
    [ -z "${6:-}" ] || plutil -insert session.user.email -string "$6" "$tmp"
  fi
  mv -f "$tmp" "$AUTH_STATE"
}

require_arc() {
  [ -d "$APP" ] || die "$APP not found."
  [ -f "$AUTH_STATE" ] || die "No Arc data found. Open Arc once, quit it, then try again."
}

make_backup() {
  local target
  target="$SUPPORT/Arc-backup-$(date +%Y%m%d-%H%M%S)"
  cp -cRp "$ARC_DIR" "$target"
  chmod 700 "$target"
  say "✓ Backed up to $target"
}

# ---- Temporary credential: placed in the login keychain for Arc to pick up ----

keychain_service() {
  printf 'firebase_auth_%s' "$(json_get "$FIREBASE_PLIST" GOOGLE_APP_ID)"
}

temp_exists() { security find-generic-password -a "$KEYCHAIN_ACCOUNT" -s "$(keychain_service)" >/dev/null 2>&1; }

temp_cleanup() {
  if temp_exists; then
    security delete-generic-password -a "$KEYCHAIN_ACCOUNT" -s "$(keychain_service)" >/dev/null 2>&1 &&
      say "✓ Temporary credential removed"
  fi
}

xml_escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

xml_string() { printf '<string>%s</string>' "$(xml_escape "$1")"; }

xml_ref() { printf '<key>%s</key><dict><key>CF$UID</key><integer>%s</integer></dict>' "$1" "$2"; }

xml_class() {
  printf '<dict><key>$classname</key><string>%s</string>' "$1"
  printf '<key>$classes</key><array><string>%s</string><string>NSObject</string></array></dict>' "$1"
}

# The NSKeyedArchiver plist that -[FIRUser initWithCoder:] reads. The short-lived access token is
# left out: Arc then fetches one with the refresh token, and the item stays small enough for
# `security -i`. Each "# n" is the object's index in $objects.
build_credential() {
  local email_ref=0
  [ -z "$ACCOUNT_EMAIL" ] || email_ref=8
  printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
  printf '<key>$version</key><integer>100000</integer><key>$archiver</key><string>NSKeyedArchiver</string>'
  printf '<key>$top</key><dict>%s</dict><key>$objects</key><array>' "$(xml_ref "$KEYCHAIN_ACCOUNT" 1)"
  printf '<string>$null</string>' # 0
  printf '<dict>'                 # 1
  xml_ref '$class' 2
  xml_ref userID 3
  xml_ref APIKey 4
  xml_ref firebaseAppID 5
  xml_ref tokenService 6
  xml_ref email "$email_ref"
  printf '<key>anonymous</key><false/><key>hasEmailPassword</key><true/>'
  printf '<key>emailVerified</key><%s/></dict>' "$ACCOUNT_VERIFIED"
  xml_class FIRUser                                 # 2
  xml_string "$ACCOUNT_ID"                          # 3
  xml_string "$(json_get "$FIREBASE_PLIST" API_KEY)" # 4
  xml_string "$(json_get "$FIREBASE_PLIST" GOOGLE_APP_ID)" # 5
  printf '<dict>%s%s%s</dict>' "$(xml_ref '$class' 7)" "$(xml_ref APIKey 4)" "$(xml_ref refreshToken 9)" # 6
  xml_class FIRSecureTokenService # 7
  xml_string "$ACCOUNT_EMAIL"     # 8
  xml_string "$ACCOUNT_TOKEN"     # 9
  printf '</array></dict></plist>'
}

# Only Arc is trusted to read the item. The secret goes through stdin, never through argv.
temp_store() {
  local hex command
  hex="$(build_credential | plutil -convert binary1 -o - - | xxd -p | tr -d '\n')"
  command="add-generic-password -a $KEYCHAIN_ACCOUNT -s $(keychain_service) -l \"Arc login (temporary)\" -T $APP -X $hex"
  [ "${#command}" -lt 4000 ] || die "The credential is too long to store in the keychain." # security -i truncates lines at 4096
  printf '%s\n' "$command" | security -i >/dev/null 2>&1 || true
  temp_exists || die "Could not write to the login keychain."
}

# ---- Server checks ----

ACCOUNT_ID="" ACCOUNT_TOKEN="" ACCOUNT_EMAIL="" ACCOUNT_NAME="" ACCOUNT_AVATAR="" ACCOUNT_CREATED="" ACCOUNT_VERIFIED=false
HTTP_STATUS="" HTTP_BODY=""

read_token() {
  [ -f "$ENV_FILE" ] || return 0
  sed -nE 's/^[[:space:]]*(export[[:space:]]+)?ARC_REFRESH_TOKEN[[:space:]]*=//p' "$ENV_FILE" |
    head -1 | tr -d "\"'[:space:]"
}

# Takes a curl config on stdin, so secrets stay out of argv. Skips proxies and ~/.curlrc.
fetch() {
  local output
  output="$(curl -q --silent --globoff --noproxy '*' --proto '=https' --max-time 20 \
    --write-out '\n%{http_code}' --config -)" || die "Connection failed. Check your network."
  HTTP_STATUS="${output##*$'\n'}"
  HTTP_BODY="${output%$'\n'*}"
}

body_get() { printf '%s' "$HTTP_BODY" | json_get - "$1"; }

# Print only a constant-style code such as INVALID_REFRESH_TOKEN, never the raw response.
error_code() {
  local field code
  for field in error.message error.status; do
    code="$(body_get "$field" | grep -oE '^[A-Z][A-Z_]+' | head -1 || true)"
    if [ -n "$code" ]; then
      printf '%s' "$code"
      return
    fi
  done
  printf 'unknown error'
}

server_die() { die "$1 (HTTP $HTTP_STATUS, $(error_code))."; }

# Check the token, account, sync data and encryption key, and fill in ACCOUNT_*.
verify_account() {
  local token api_key id_token created remote
  token="$(read_token)"
  [ -n "$token" ] || die "No token. Set ARC_REFRESH_TOKEN in $ENV_FILE, or use the local command."
  case "$token" in
    eyJ* | AIza* | *[!A-Za-z0-9_./~+=-]*) token="" ;;
  esac
  [ "${#token}" -ge 60 ] || die "The value in .env is not a refresh token (maybe a short-lived token, API key or Recovery Phrase). Nothing was sent."
  api_key="$(json_get "$FIREBASE_PLIST" API_KEY)"

  fetch < <(printf 'url = "https://securetoken.googleapis.com/v1/token?key=%s"\n' "$api_key"
    printf 'data-urlencode = "grant_type=refresh_token"\ndata-urlencode = "refresh_token=%s"\n' "$token")
  [ "$HTTP_STATUS" = 200 ] || server_die "The refresh token was rejected"
  [ "$(body_get project_id)" = "$(json_get "$FIREBASE_PLIST" GCM_SENDER_ID)" ] || die "The refresh token does not belong to Arc."
  ACCOUNT_ID="$(body_get user_id)"
  ACCOUNT_TOKEN="$(body_get refresh_token)"
  id_token="$(body_get id_token)"
  case "$ACCOUNT_ID" in "" | *[!A-Za-z0-9_-]*) die "The server returned an unexpected account ID." ;; esac
  [ -n "$ACCOUNT_TOKEN" ] && [ -n "$id_token" ] || die "The server returned no token."
  say "✓ Refresh token is valid"

  fetch < <(printf 'url = "https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=%s"\n' "$api_key"
    printf 'header = "Content-Type: application/json"\ndata = "{\\"idToken\\":\\"%s\\"}"\n' "$id_token")
  [ "$HTTP_STATUS" = 200 ] || server_die "Could not read the account"
  [ "$(body_get users.0.localId)" = "$ACCOUNT_ID" ] || die "The account does not match the refresh token."
  ACCOUNT_EMAIL="$(body_get users.0.email)"
  ACCOUNT_NAME="$(body_get users.0.displayName)"
  [ -n "$ACCOUNT_NAME" ] || ACCOUNT_NAME="${ACCOUNT_EMAIL%%@*}"
  [ -n "$ACCOUNT_NAME" ] || ACCOUNT_NAME="Arc User"
  ACCOUNT_AVATAR="$(body_get users.0.photoUrl)"
  [ "$(body_get users.0.emailVerified)" != true ] || ACCOUNT_VERIFIED=true
  created="$(body_get users.0.createdAt)" # Unix milliseconds
  case "$created" in "" | *[!0-9]*) created=0 ;; esac
  ACCOUNT_CREATED="$((created / 1000 - APPLE_EPOCH)).$(printf '%03d' $((created % 1000)))"

  fetch < <(printf 'url = "https://firestore.googleapis.com/v1/projects/%s/databases/(default)/documents/sync/sidebar/%s/%s"\n' \
    "$(json_get "$FIREBASE_PLIST" PROJECT_ID)" "$ACCOUNT_ID" 'metadata%7CcurrentEncryptionKeyHash'
    printf 'header = "Authorization: Bearer %s"\n' "$id_token")
  [ "$HTTP_STATUS" = 200 ] || server_die "Could not read the sync data"
  say "✓ Sync data is readable"

  # Local keys are stored under their SHA-256, the same ID the server publishes.
  remote="$(body_get fields.encryptionKeyId.stringValue)"
  if [ -z "$remote" ] || ! json_get "$KEY_FILE" encryptionKeysByID | grep -ixF -e "$remote" >/dev/null; then
    die "This Mac does not have the encryption key currently used for sync. Nothing was imported, to protect your data."
  fi
  say "✓ Encryption key matches"
}

# ---- Commands ----

cmd_setup() {
  local version changed=0 deletions before taken=0 synced=0 end
  require_arc
  version="$(app_version)"
  if [ "$version" != "$VERSION" ]; then
    say "Note: this Mac has Arc $version; this script was only checked with $VERSION."
    confirm "Continue?" || die "Cancelled. Nothing was changed."
  fi

  if ! flags_applied; then apply_flags; changed=1; fi
  say "✓ Shutdown screen and banner are off"
  temp_cleanup

  if [ "$(session_kind)" = account ]; then
    local_mode_off
    say "✓ Already signed in, nothing to import"
    if [ "$changed" = 1 ] && [ -n "$(arc_pid)" ]; then
      say "Quit Arc with Cmd+Q and open it again to apply the change."
    fi
    return
  fi

  [ ! -f "$ENV_FILE" ] || chmod 600 "$ENV_FILE"
  verify_account

  deletions="$(json_get "$SIDEBAR" firebaseSyncState.unacknowledgedItemDeletions)"
  if [ "${deletions:-0}" -gt 0 ]; then
    say "Note: this Mac has $deletions unsynced deletion(s). Once sync resumes, other devices may delete those items too."
    confirm "Continue?" || die "Cancelled. Nothing was imported."
  fi

  wait_for_exit
  make_backup
  before="$(last_synced)"

  # From here on, always remove the temporary credential on exit: success, failure or Ctrl+C.
  trap temp_cleanup EXIT
  trap 'exit 130' INT TERM
  temp_store
  local_mode_off
  edit_session set "$ACCOUNT_ID" "$ACCOUNT_NAME" "${ACCOUNT_AVATAR:-about:blank}" "$ACCOUNT_CREATED" "$ACCOUNT_EMAIL"
  say "✓ Credential stored, opening Arc"
  say "  If macOS asks about the keychain: check that the app is Arc, enter your Mac password and click Allow."
  env -u "$TEST_ENV" open -a "$APP"

  end=$((SECONDS + WATCH_SECONDS))
  while [ "$SECONDS" -lt "$end" ]; do
    sleep 2
    [ "$(session_id)" = "$ACCOUNT_ID" ] || { sleep 1; [ "$(session_id)" = "$ACCOUNT_ID" ]; } ||
      die "Arc did not accept the sign-in. Your backup is intact; you can use the local command instead."
    temp_exists || taken=1
    case "$(last_synced)" in "" | "$before") ;; *) synced=1 ;; esac
    if [ "$taken$synced" = 11 ]; then break; fi
  done

  [ "$taken" = 1 ] || die "Arc did not pick up the credential. Quit and reopen Arc once, then run setup again."
  say "✓ Arc picked up the credential; no temporary copy is left"
  if [ "$synced" = 1 ]; then
    say "✓ Sync is working. From now on, open Arc from the Dock as usual."
  else
    say "No sync activity yet. Check again later with the status command."
  fi
}

cmd_status() {
  local version pid stamp health
  require_arc
  version="$(app_version)"
  pid="$(arc_pid)"
  stamp="$(last_synced)"
  health="$(json_get "$SIDEBAR" firebaseSyncState.syncHealthStatus)"

  if [ "$version" = "$VERSION" ]; then say "Arc version      $version"; else say "Arc version      $version (only checked with $VERSION)"; fi
  if [ -z "$pid" ]; then
    say "Running          no"
  elif ps -Eww -o command= -p "$pid" | LC_ALL=C grep -c "$TEST_ENV=1" >/dev/null; then
    say "Running          yes, local mode"
  else
    say "Running          yes, normal mode"
  fi
  if flags_applied; then say "Shutdown screen  off"; else say "Shutdown screen  not turned off, run setup"; fi
  case "$(session_kind)" in
    account) say "Sign-in          account" ;;
    local)
      if [ -f "$AGENT_PLIST" ]; then
        say "Sign-in          local identity (no sync), survives restarts"
      else
        say "Sign-in          local identity (no sync), run local to keep it after restarts"
      fi
      ;;
    none) say "Sign-in          signed out" ;;
  esac
  if [ -n "$(json_get "$KEY_FILE" encryptionKeysByID)" ]; then say "Encryption key   present"; else say "Encryption key   missing"; fi
  if [ -n "$stamp" ]; then
    say "Last sync        $(date -r $((${stamp%.*} + APPLE_EPOCH)) '+%Y-%m-%d %H:%M:%S')"
  else
    say "Last sync        none recorded"
  fi
  say "Sync health      ${health:-none recorded}"
  if [ -n "$(read_token)" ]; then say "Token in .env    present"; else say "Token in .env    none"; fi
  if temp_exists; then say "Temp credential  left over, setup removes it"; else say "Temp credential  none"; fi
}

cmd_local() {
  require_arc
  [ "$(session_kind)" != account ] || die "Already signed in. Open Arc from the Dock as usual."
  flags_applied || apply_flags
  wait_for_exit
  if [ "$(session_kind)" = none ]; then
    edit_session set "local-$(uuidgen | tr -d - | tr 'A-F' 'a-f')" "Arc User" about:blank "$(($(date +%s) - APPLE_EPOCH))"
  fi
  local_mode_on
  open --env "$TEST_ENV=1" -a "$APP"
  say "✓ Arc opened with a local identity. From now on, open Arc from the Dock as usual, also after a restart."
}

cmd_backup() {
  require_arc
  wait_for_exit
  make_backup
  say "  It contains your encryption key and browsing data. Do not share or upload it."
}

cmd_undo() {
  local kind
  require_arc
  kind="$(session_kind)"
  if [ "$kind" = account ]; then
    say "Warning: with the shutdown flags restored, Arc will sign you out on its next launch, and password sign-in is disabled on the server."
    confirm "Undo anyway?" || die "Cancelled. Nothing was changed."
  fi
  wait_for_exit
  remove_flags
  local_mode_off
  if [ "$kind" = local ]; then edit_session remove; fi
  say "✓ Undone"
}

case "${1:-}" in
  setup | status | local | backup | undo)
    [ $# -eq 1 ] || die "Run one command at a time."
    "cmd_$1"
    ;;
  *)
    usage
    exit 1
    ;;
esac
