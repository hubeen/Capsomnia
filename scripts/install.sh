#!/bin/zsh
set -euo pipefail

APP_NAME=Capsomnia
LABEL=com.github.fuji-mak.capsomnia
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CURRENT_USER="$(id -un)"
CURRENT_UID="$(id -u)"
TEST_ROOT="${CAPSOMNIA_TEST_ROOT:-}"
if [[ -n "$TEST_ROOT" ]]; then
  APP_BUNDLE="$TEST_ROOT/home/Applications/$APP_NAME.app"; LOG_DIR="$TEST_ROOT/home/Library/Logs/$APP_NAME"; LAUNCH_AGENT="$TEST_ROOT/home/Library/LaunchAgents/$LABEL.plist"
  HELPER_PATH="$TEST_ROOT/Library/PrivilegedHelperTools/capsomnia-pmset"; SUDOERS_PATH="$TEST_ROOT/etc/sudoers.d/capsomnia"; RECEIPT_DIR="$TEST_ROOT/Library/Application Support/Capsomnia"
else
  APP_BUNDLE="$HOME/Applications/$APP_NAME.app"; LOG_DIR="$HOME/Library/Logs/$APP_NAME"; LAUNCH_AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
  HELPER_PATH=/Library/PrivilegedHelperTools/capsomnia-pmset; SUDOERS_PATH=/etc/sudoers.d/capsomnia; RECEIPT_DIR="/Library/Application Support/Capsomnia"
fi
RECEIPT_PATH="$RECEIPT_DIR/source-install.receipt"
TRANSACTIONS_DIR="$RECEIPT_DIR/transactions"
LOCK_DIR="$RECEIPT_DIR/lifecycle.lock"
build_tmp="$(mktemp -d)"; sudoers_tmp=""; receipt_tmp=""; journal=""; committed=false; rolling_back=false; lock_acquired=false

priv() {
  if [[ -z "$TEST_ROOT" ]]; then /usr/bin/sudo "$@"; return; fi
  if [[ "$1" == /usr/bin/install ]]; then
    local -a filtered; local skip=false arg
    for arg in "$@"; do
      if [[ "$skip" == true ]]; then skip=false; continue; fi
      case "$arg" in -o|-g) skip=true ;; *) filtered+=("$arg") ;; esac
    done
    command "${filtered[@]}"
  else
    command "$@"
  fi
}
fail() { echo "$*" >&2; exit 1; }
[[ "$CURRENT_USER" != *[!A-Za-z0-9._-]* ]] || fail "Unsupported macOS short user name for sudoers: $CURRENT_USER"
inject() { [[ -n "$TEST_ROOT" && ",${CAPSOMNIA_TEST_FAIL_STEP:-}," == *",$1",* ]] && return 1 || return 0; }
pause_at() {
  [[ -n "$TEST_ROOT" && "${CAPSOMNIA_TEST_PAUSE_STEP:-}" == "$1" ]] || return 0
  write_state "pause-$1-ready"
  while true; do /bin/sleep 1; done
}
process_running() {
  if [[ -n "$TEST_ROOT" ]]; then pgrep -x "$APP_NAME" >/dev/null 2>&1; else /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; fi
}
observe_process_running() {
  local exit_status
  if process_running; then
    print true
    return 0
  else
    exit_status=$?
  fi
  [[ "$exit_status" -eq 1 ]] || return 1
  print false
}
observe_launch_loaded() {
  local exit_status
  if launchctl print "gui/$CURRENT_UID/$LABEL" >/dev/null 2>&1; then
    print true
    return 0
  else
    exit_status=$?
  fi
  [[ "$exit_status" -eq 113 ]] || return 1
  print false
}
observe_launch_disabled() {
  local output
  output="$(launchctl print-disabled "gui/$CURRENT_UID" 2>/dev/null)" || return 1
  if print -r -- "$output" | /usr/bin/grep -q "\"$LABEL\" => true"; then print true; else print false; fi
}
stop_process() {
  if [[ -n "$TEST_ROOT" ]]; then pkill -x "$APP_NAME" 2>/dev/null || true; else /usr/bin/pkill -x "$APP_NAME" 2>/dev/null || true; fi
}
acquire_lifecycle_lock() {
  local owner_pid
  if priv /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
    print -r -- "$$" | priv /usr/bin/tee "$LOCK_DIR/pid" >/dev/null
    lock_acquired=true
    return 0
  fi
  owner_pid="$(priv /bin/cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [[ -n "$owner_pid" && "$owner_pid" != *[!0-9]* ]] && ! /bin/kill -0 "$owner_pid" 2>/dev/null; then
    priv /bin/rm -rf "$LOCK_DIR"
    priv /bin/mkdir "$LOCK_DIR"
    print -r -- "$$" | priv /usr/bin/tee "$LOCK_DIR/pid" >/dev/null
    lock_acquired=true
    return 0
  fi
  return 1
}
release_lifecycle_lock() {
  [[ "$lock_acquired" == true ]] || return 0
  priv /bin/rm -rf "$LOCK_DIR"
  lock_acquired=false
}

# A receipt is trusted only when every recorded target has the expected canonical identity.
asset_kind() { /usr/bin/stat -f %HT "$1"; }
regular_asset() { [[ -f "$1" && ! -L "$1" && "$(asset_kind "$1")" == "Regular File" ]]; }
directory_asset() { [[ -d "$1" && ! -L "$1" && "$(asset_kind "$1")" == "Directory" ]]; }
file_hash() { priv /bin/cat "$1" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'; }
tree_hash() {
  if /usr/bin/find "$1" -type l -print | /usr/bin/grep -q .; then return 1; fi
  local root="${1:A}" path relative kind metadata digest
  {
    while IFS= read -r path; do
      relative="${path#$root/}"
      if [[ "$path" == "$root" ]]; then relative=.; fi
      kind="$(asset_kind "$path")"
      metadata="$(asset_metadata "$path")"
      digest=-
      if [[ -f "$path" ]]; then digest="$(file_hash "$path")"; fi
      print -r -- "$relative	$kind	$metadata	$digest"
    done < <(/usr/bin/find -s "$root" -print)
  } | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}
asset_metadata() { /usr/bin/stat -f '%u:%g:%Lp' "$1"; }
canonical_path() { print -r -- "${1:A}"; }
receipt_contents() {
  local transaction_id="$1"
  print -r -- "format=Capsomnia-source-install-v3"
  print -r -- "transaction_id=$transaction_id"
  print -r -- "user=$CURRENT_USER"
  print -r -- "uid=$CURRENT_UID"
  print -r -- "app_path=$(canonical_path "$APP_BUNDLE")"
  print -r -- "app_type=$(asset_kind "$APP_BUNDLE")"
  print -r -- "app_metadata=$(asset_metadata "$APP_BUNDLE")"
  print -r -- "app_tree_sha256=$(tree_hash "$APP_BUNDLE")"
  print -r -- "launch_agent_path=$(canonical_path "$LAUNCH_AGENT")"
  print -r -- "launch_agent_type=$(asset_kind "$LAUNCH_AGENT")"
  print -r -- "launch_agent_metadata=$(asset_metadata "$LAUNCH_AGENT")"
  print -r -- "launch_agent_sha256=$(file_hash "$LAUNCH_AGENT")"
  print -r -- "helper_path=$(canonical_path "$HELPER_PATH")"
  print -r -- "helper_type=$(asset_kind "$HELPER_PATH")"
  print -r -- "helper_metadata=$(asset_metadata "$HELPER_PATH")"
  print -r -- "helper_sha256=$(file_hash "$HELPER_PATH")"
  print -r -- "sudoers_path=$(canonical_path "$SUDOERS_PATH")"
  print -r -- "sudoers_type=$(asset_kind "$SUDOERS_PATH")"
  print -r -- "sudoers_metadata=$(asset_metadata "$SUDOERS_PATH")"
  print -r -- "sudoers_sha256=$(file_hash "$SUDOERS_PATH")"
}
receipt_matches() {
  directory_asset "$APP_BUNDLE" && regular_asset "$LAUNCH_AGENT" && regular_asset "$HELPER_PATH" && regular_asset "$SUDOERS_PATH" && regular_asset "$RECEIPT_PATH" || return 1
  [[ -n "$TEST_ROOT" || "$(priv /usr/bin/stat -f '%u:%g:%Lp' "$RECEIPT_PATH")" == "0:0:644" ]] || return 1
  local stored transaction_id
  stored="$(priv /bin/cat "$RECEIPT_PATH")"
  transaction_id="$(print -r -- "$stored" | /usr/bin/awk -F= '$1 == "transaction_id" { print $2; exit }')"
  [[ -n "$transaction_id" && "$transaction_id" != *[^0-9a-f-]* ]] || return 1
  local expected
  expected="$(receipt_contents "$transaction_id")"
  if [[ "$stored" != "$expected" ]]; then
    [[ -n "$TEST_ROOT" ]] && /usr/bin/diff -u <(print -r -- "$stored") <(print -r -- "$expected") >&2 || true
    return 1
  fi
}
any_target_exists() { [[ -e "$APP_BUNDLE" || -L "$APP_BUNDLE" || -e "$LAUNCH_AGENT" || -L "$LAUNCH_AGENT" || -e "$HELPER_PATH" || -L "$HELPER_PATH" || -e "$SUDOERS_PATH" || -L "$SUDOERS_PATH" || -e "$RECEIPT_PATH" || -L "$RECEIPT_PATH" ]]; }

write_state() { priv /usr/bin/touch "$journal/$1"; }
snapshot() {
  local path="$1" name="$2"
  write_state "pre-$name-snapshot-started"
  inject "snapshot-$name" || return 1
  if [[ -e "$path" || -L "$path" ]]; then
    priv /usr/bin/ditto "$path" "$journal/$name"
    write_state "pre-$name-present"
  else
    write_state "pre-$name-absent"
  fi
  write_state "pre-$name-snapshot-complete"
}
restore_snapshot() {
  local path="$1" name="$2"
  inject "restore-$name" || return 1
  [[ -e "$journal/pre-$name-snapshot-complete" ]] || return 1
  if [[ -e "$journal/pre-$name-present" ]]; then
    priv /bin/rm -rf "$path" && priv /usr/bin/ditto "$journal/$name" "$path"
  elif [[ -e "$journal/pre-$name-absent" ]]; then
    priv /bin/rm -rf "$path"
  else
    return 1
  fi
}
was_loaded=false; was_enabled=false; was_disabled=false; was_running=false
capture_runtime_state() {
  was_loaded="$(observe_launch_loaded)" || return 1
  was_disabled="$(observe_launch_disabled)" || return 1
  was_running="$(observe_process_running)" || return 1
  [[ "$was_disabled" == false ]] && was_enabled=true
  [[ "$was_loaded" == true ]] && write_state prior-loaded
  [[ "$was_enabled" == true ]] && write_state prior-enabled
  [[ "$was_disabled" == true ]] && write_state prior-disabled
  [[ "$was_running" == true ]] && write_state prior-running
  write_state runtime-captured
  return 0
}
restore_runtime_state() {
  [[ -e "$journal/runtime-captured" ]] || return 1
  launchctl bootout "gui/$CURRENT_UID" "$LAUNCH_AGENT" 2>/dev/null || true
  if [[ -e "$journal/prior-loaded" ]]; then
    launchctl bootstrap "gui/$CURRENT_UID" "$LAUNCH_AGENT" || return 1
  fi
  if [[ -e "$journal/prior-enabled" ]]; then
    launchctl enable "gui/$CURRENT_UID/$LABEL" || return 1
  elif [[ -e "$journal/prior-disabled" ]]; then
    launchctl disable "gui/$CURRENT_UID/$LABEL" || return 1
  fi
  if [[ -e "$journal/prior-running" ]]; then
    /usr/bin/open "$APP_BUNDLE" || return 1
  else
    stop_process
  fi
}
verify_runtime_state() {
  local loaded disabled running
  local expected_loaded=false expected_disabled=false expected_running=false
  loaded="$(observe_launch_loaded)" || return 1
  disabled="$(observe_launch_disabled)" || return 1
  running="$(observe_process_running)" || return 1
  [[ -e "$journal/prior-loaded" ]] && expected_loaded=true
  [[ -e "$journal/prior-disabled" ]] && expected_disabled=true
  [[ -e "$journal/prior-running" ]] && expected_running=true
  [[ "$loaded" == "$expected_loaded" ]] || return 1
  [[ "$disabled" == "$expected_disabled" ]] || return 1
  [[ "$running" == "$expected_running" ]] || return 1
  return 0
}
pmset_state() { if [[ -n "$TEST_ROOT" ]]; then capsomnia-pmset-get; else /usr/bin/pmset -g; fi }
set_sleep_off() { if [[ -n "$TEST_ROOT" ]]; then capsomnia-pmset-off; else priv /usr/bin/pmset -a disablesleep 0; fi }
restore_normal_sleep() {
  inject sleep-restore || return 1
  if [[ -n "$TEST_ROOT" ]]; then
    set_sleep_off || return 1
  elif [[ -x "$HELPER_PATH" && ! -L "$HELPER_PATH" ]]; then
    priv "$HELPER_PATH" off || set_sleep_off || return 1
  else
    set_sleep_off || return 1
  fi
  pmset_state | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'
}
verify_helper_contract() {
  local helper_status
  set +e
  "$HELPER_PATH" invalid-mode >/dev/null 2>&1
  helper_status=$?
  set -e
  [[ "$helper_status" -eq 64 ]]
}
rollback() {
  [[ -n "$journal" && "$rolling_back" == false ]] || return 1; rolling_back=true; write_state rollback-started || true
  local bad=false
  restore_snapshot "$APP_BUNDLE" app || bad=true; restore_snapshot "$LAUNCH_AGENT" launch-agent || bad=true; restore_snapshot "$HELPER_PATH" helper || bad=true; restore_snapshot "$SUDOERS_PATH" sudoers || bad=true; restore_snapshot "$RECEIPT_PATH" receipt || bad=true
  inject rollback || bad=true
  restore_runtime_state || bad=true
  if inject rollback-sleep; then restore_normal_sleep || bad=true; else bad=true; fi
  verify_runtime_state || bad=true
  if [[ "$bad" == true ]]; then
    write_state rollback-unverified || true
    write_state "recovery-$txid" || true
    echo "Install rollback could not be verified. Recovery ID: $txid" >&2
    echo "Evidence preserved at: $journal" >&2
    echo "Recovery: /usr/bin/sudo /usr/bin/pmset -a disablesleep 0; /usr/bin/pmset -g | /usr/bin/grep SleepDisabled" >&2
    journal=""
    return 1
  fi
  write_state rollback-complete || true; priv /bin/rm -rf "$journal"; journal=""; return 0
}
cleanup() { local exit_status=$?; trap - EXIT INT TERM HUP; [[ "$committed" == true ]] || rollback || true; release_lifecycle_lock || true; [[ -n "$sudoers_tmp" ]] && /bin/rm -f "$sudoers_tmp"; [[ -n "$receipt_tmp" ]] && /bin/rm -f "$receipt_tmp"; /bin/rm -rf "$build_tmp"; exit "$exit_status"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

cd "$ROOT_DIR"
if [[ -n "$TEST_ROOT" && -n "${CAPSOMNIA_TEST_BUILT_APP:-}" ]]; then BUILT_APP="$CAPSOMNIA_TEST_BUILT_APP"; else BUILT_APP="$("$ROOT_DIR/scripts/build-app.sh" "$build_tmp/$APP_NAME.app")"; fi
[[ -x "$BUILT_APP/Contents/MacOS/$APP_NAME" && -x "$ROOT_DIR/.build/release/capsomnia-pmset" ]] || fail "Build validation failed; no installed files were changed."
mkdir -p "${APP_BUNDLE:h}" "$LOG_DIR" "${LAUNCH_AGENT:h}"
if [[ -e "$RECEIPT_DIR" ]]; then
  [[ -d "$RECEIPT_DIR" && ! -L "$RECEIPT_DIR" ]] || fail "Refusing to use an untrusted source receipt directory: $RECEIPT_DIR"
  if [[ -z "$TEST_ROOT" && "$(/usr/bin/stat -f '%u:%Lp' "$RECEIPT_DIR")" != "0:755" ]]; then
    fail "Refusing to use an untrusted source receipt directory: $RECEIPT_DIR"
  fi
fi
priv /usr/bin/install -d -o root -g wheel -m 0755 "$RECEIPT_DIR" "$TRANSACTIONS_DIR"
acquire_lifecycle_lock || fail "Another Capsomnia install or uninstall is active; no managed files were changed."
if any_target_exists && ! receipt_matches; then fail "Refusing to replace Capsomnia assets: source ownership cannot be proven for every target."; fi
txid="$(/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]')"
journal_candidate="$TRANSACTIONS_DIR/$txid"
priv /usr/bin/install -d -o root -g wheel -m 0700 "$journal_candidate"
journal="$journal_candidate"
write_state "transaction-$txid"
write_state state-prepared
if ! capture_runtime_state; then
  write_state runtime-observation-unverified || true
  echo "Install runtime state could not be observed. Recovery ID: $txid" >&2
  echo "Evidence preserved at: $journal" >&2
  journal=""
  fail "Install stopped before mutation because runtime state was unknown."
fi
if ! snapshot "$APP_BUNDLE" app ||
   ! snapshot "$LAUNCH_AGENT" launch-agent ||
   ! snapshot "$HELPER_PATH" helper ||
   ! snapshot "$SUDOERS_PATH" sudoers ||
   ! snapshot "$RECEIPT_PATH" receipt; then
  rollback || true
  fail "Install snapshot failed before mutation; recovery evidence was retained."
fi
write_state state-mutating
perform_install() {
  launchctl bootout "gui/$CURRENT_UID" "$LAUNCH_AGENT" 2>/dev/null || true; stop_process
  restore_normal_sleep || return 1
  write_state sleep-normal-before-mutation
  write_state before-app
  inject app && /bin/rm -rf "$APP_BUNDLE" && /usr/bin/ditto "$BUILT_APP" "$APP_BUNDLE" || return 1
  write_state after-app
  inject after-app || return 1
  pause_at after-app
  if [[ -n "$TEST_ROOT" && "${CAPSOMNIA_TEST_UNSAFE_SLEEP:-}" == 1 ]]; then capsomnia-pmset-on; fi
  inject authorization || return 1
  priv /usr/bin/install -d -o root -g wheel -m 0755 "${HELPER_PATH:h}" "${SUDOERS_PATH:h}" "$RECEIPT_DIR" || return 1
  write_state before-helper
  inject helper && priv /usr/bin/install -o root -g wheel -m 0755 "$ROOT_DIR/.build/release/capsomnia-pmset" "$HELPER_PATH" || return 1
  write_state after-helper
  inject after-helper || return 1
  sudoers_tmp="$(mktemp)"
  {
    print -r -- "# Allow Capsomnia to toggle only its fixed pmset helper."
    print -r -- "$CURRENT_USER ALL=(root) NOPASSWD: $HELPER_PATH on, $HELPER_PATH off, $HELPER_PATH display-sleep"
  } > "$sudoers_tmp"
  write_state before-sudoers
  inject sudoers && /usr/sbin/visudo -cf "$sudoers_tmp" && priv /usr/bin/install -o root -g wheel -m 0440 "$sudoers_tmp" "$SUDOERS_PATH" || return 1
  write_state after-sudoers
  inject after-sudoers || return 1
  write_state before-launch-agent
  inject launch-agent || return 1
  cat > "$LAUNCH_AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>$LABEL</string><key>ProgramArguments</key><array><string>$APP_BUNDLE/Contents/MacOS/$APP_NAME</string></array><key>RunAtLoad</key><true/></dict></plist>
EOF
  launchctl bootstrap "gui/$CURRENT_UID" "$LAUNCH_AGENT" && launchctl enable "gui/$CURRENT_UID/$LABEL" || return 1
  write_state after-launch-agent
  inject after-launch-agent || return 1
  receipt_tmp="$(mktemp)"
  write_state before-receipt
  inject receipt && receipt_contents "$txid" > "$receipt_tmp" && priv /usr/bin/install -o root -g wheel -m 0644 "$receipt_tmp" "$RECEIPT_PATH" || return 1
  write_state after-receipt
  inject after-receipt || return 1
}
perform_install || { rollback || exit 1; fail "Install failed; source-owned changes were rolled back."; }
if ! receipt_matches; then
  rollback || true
  fail "Installed asset verification failed; source-owned changes were rolled back."
fi
if ! launchctl print "gui/$CURRENT_UID/$LABEL" >/dev/null 2>&1; then
  rollback || true
  fail "LaunchAgent verification failed; source-owned changes were rolled back."
fi
verify_helper_contract || { rollback || true; fail "Privileged helper contract verification failed; source-owned changes were rolled back."; }
write_state commit-marker
committed=true
priv /bin/rm -rf "$journal"
journal=""
echo "Installed $APP_NAME."
