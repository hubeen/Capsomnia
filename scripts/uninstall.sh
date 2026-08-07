#!/bin/zsh
set -euo pipefail

APP_NAME=Capsomnia
LABEL=com.github.fuji-mak.capsomnia
CURRENT_USER="$(id -un)"; CURRENT_UID="$(id -u)"; TEST_ROOT="${CAPSOMNIA_TEST_ROOT:-}"
if [[ -n "$TEST_ROOT" ]]; then
  APP_BUNDLE="$TEST_ROOT/home/Applications/$APP_NAME.app"; LAUNCH_AGENT="$TEST_ROOT/home/Library/LaunchAgents/$LABEL.plist"; SYSTEM_APP_BUNDLE="$TEST_ROOT/Applications/$APP_NAME.app"; SYSTEM_LAUNCH_AGENT="$TEST_ROOT/Library/LaunchAgents/$LABEL.plist"; HELPER_PATH="$TEST_ROOT/Library/PrivilegedHelperTools/capsomnia-pmset"; SUDOERS_PATH="$TEST_ROOT/etc/sudoers.d/capsomnia"; RECEIPT_PATH="$TEST_ROOT/Library/Application Support/Capsomnia/source-install.receipt"; PACKAGE_RECEIPT_PATH="$TEST_ROOT/Library/Application Support/Capsomnia/package-install.receipt"
else
  APP_BUNDLE="$HOME/Applications/$APP_NAME.app"; LAUNCH_AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"; SYSTEM_APP_BUNDLE="/Applications/$APP_NAME.app"; SYSTEM_LAUNCH_AGENT="/Library/LaunchAgents/$LABEL.plist"; HELPER_PATH=/Library/PrivilegedHelperTools/capsomnia-pmset; SUDOERS_PATH=/etc/sudoers.d/capsomnia; RECEIPT_PATH="/Library/Application Support/Capsomnia/source-install.receipt"; PACKAGE_RECEIPT_PATH="/Library/Application Support/Capsomnia/package-install.receipt"
fi
RECEIPT_DIR="${RECEIPT_PATH:h}"
LOCK_DIR="$RECEIPT_DIR/lifecycle.lock"
lock_acquired=false; uninstall_journal=""; uninstall_committed=false; uninstall_agent=""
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
process_running() {
  if [[ -n "$TEST_ROOT" ]]; then pgrep -x "$APP_NAME" >/dev/null 2>&1; else /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; fi
}
observe_process_running() {
  local exit_status
  if process_running; then print true; return 0; else exit_status=$?; fi
  [[ "$exit_status" -eq 1 ]] || return 1
  print false
}
observe_launch_loaded() {
  local exit_status
  if launchctl print "gui/$CURRENT_UID/$LABEL" >/dev/null 2>&1; then print true; return 0; else exit_status=$?; fi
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
write_uninstall_state() { priv /usr/bin/touch "$uninstall_journal/$1"; }
snapshot_uninstall_asset() {
  local path="$1" name="$2"
  write_uninstall_state "pre-$name-snapshot-started"
  if [[ -e "$path" || -L "$path" ]]; then
    priv /usr/bin/ditto "$path" "$uninstall_journal/$name"
    write_uninstall_state "pre-$name-present"
    if [[ -d "$uninstall_journal/$name" && ! -L "$uninstall_journal/$name" ]]; then
      tree_hash "$uninstall_journal/$name" | priv /usr/bin/tee "$uninstall_journal/pre-$name-sha256" >/dev/null
    else
      file_hash "$uninstall_journal/$name" | priv /usr/bin/tee "$uninstall_journal/pre-$name-sha256" >/dev/null
    fi
  else
    write_uninstall_state "pre-$name-absent"
  fi
  write_uninstall_state "pre-$name-snapshot-complete"
}
restore_uninstall_asset() {
  local path="$1" name="$2"
  [[ -e "$uninstall_journal/pre-$name-snapshot-complete" ]] || return 1
  inject "restore-$name" || return 1
  if [[ -e "$uninstall_journal/pre-$name-present" ]]; then
    local expected actual
    expected="$(priv /bin/cat "$uninstall_journal/pre-$name-sha256")" || return 1
    if [[ -d "$uninstall_journal/$name" && ! -L "$uninstall_journal/$name" ]]; then
      actual="$(tree_hash "$uninstall_journal/$name")" || return 1
    else
      actual="$(file_hash "$uninstall_journal/$name")" || return 1
    fi
    [[ "$actual" == "$expected" ]] || return 1
  fi
  if [[ -e "$uninstall_journal/pre-$name-present" ]]; then
    priv /bin/rm -rf "$path"
    priv /usr/bin/ditto "$uninstall_journal/$name" "$path"
  elif [[ -e "$uninstall_journal/pre-$name-absent" ]]; then
    priv /bin/rm -rf "$path"
  else
    return 1
  fi
}
begin_uninstall_transaction() {
  local transaction_id
  transaction_id="$(/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]')"
  uninstall_journal="$RECEIPT_DIR/uninstall-transactions/$transaction_id"
  priv /usr/bin/install -d -o root -g wheel -m 0700 "$uninstall_journal"
  write_uninstall_state "transaction-$transaction_id"
}
capture_uninstall_runtime_state() {
  local loaded disabled running
  loaded="$(observe_launch_loaded)" || return 1
  disabled="$(observe_launch_disabled)" || return 1
  running="$(observe_process_running)" || return 1
  [[ "$loaded" == true ]] && write_uninstall_state prior-loaded
  [[ "$disabled" == true ]] && write_uninstall_state prior-disabled
  [[ "$disabled" == false ]] && write_uninstall_state prior-enabled
  [[ "$running" == true ]] && write_uninstall_state prior-running
  write_uninstall_state runtime-captured
}
restore_uninstall_runtime_state() {
  [[ -e "$uninstall_journal/runtime-captured" ]] || return 1
  launchctl bootout "gui/$CURRENT_UID" "$uninstall_agent" 2>/dev/null || true
  if [[ -e "$uninstall_journal/prior-loaded" ]]; then
    launchctl bootstrap "gui/$CURRENT_UID" "$uninstall_agent" || return 1
  fi
  if [[ -e "$uninstall_journal/prior-enabled" ]]; then
    launchctl enable "gui/$CURRENT_UID/$LABEL" || return 1
  elif [[ -e "$uninstall_journal/prior-disabled" ]]; then
    launchctl disable "gui/$CURRENT_UID/$LABEL" || return 1
  fi
  if [[ -e "$uninstall_journal/prior-running" ]]; then
    if [[ -n "$TEST_ROOT" ]]; then
      command "$uninstall_app/Contents/MacOS/$APP_NAME" >/dev/null 2>&1 &
    else
      /usr/bin/open "$uninstall_app"
    fi
  else
    stop_process
  fi
}
verify_uninstall_runtime_state() {
  local loaded disabled running expected_loaded=false expected_disabled=false expected_running=false
  loaded="$(observe_launch_loaded)" || return 1
  disabled="$(observe_launch_disabled)" || return 1
  running="$(observe_process_running)" || return 1
  [[ -e "$uninstall_journal/prior-loaded" ]] && expected_loaded=true
  [[ -e "$uninstall_journal/prior-disabled" ]] && expected_disabled=true
  [[ -e "$uninstall_journal/prior-running" ]] && expected_running=true
  [[ "$loaded" == "$expected_loaded" && "$disabled" == "$expected_disabled" && "$running" == "$expected_running" ]]
}
rollback_uninstall() {
  [[ -n "$uninstall_journal" ]] || return 0
  local bad=false
  restore_uninstall_asset "$uninstall_app" app || bad=true
  restore_uninstall_asset "$uninstall_agent" launch-agent || bad=true
  restore_uninstall_asset "$HELPER_PATH" helper || bad=true
  restore_uninstall_asset "$SUDOERS_PATH" sudoers || bad=true
  restore_uninstall_asset "$uninstall_receipt" receipt || bad=true
  restore_normal_sleep || bad=true
  restore_uninstall_runtime_state || bad=true
  verify_uninstall_runtime_state || bad=true
  if [[ "$bad" == true ]]; then
    local recovery_id="${uninstall_journal:t}"
    write_uninstall_state rollback-unverified || true
    echo "Uninstall rollback could not be verified. Recovery ID: $recovery_id" >&2
    echo "Evidence preserved at: $uninstall_journal" >&2
    echo "Recovery: sudo pmset -a disablesleep 0; verify managed assets against the retained snapshots before retrying." >&2
    uninstall_journal=""
    return 1
  fi
  priv /bin/rm -rf "$uninstall_journal"
  uninstall_journal=""
}
prepare_uninstall_transaction() {
  begin_uninstall_transaction
  capture_uninstall_runtime_state || fail "Uninstall stopped before mutation because runtime state was unknown."
  snapshot_uninstall_asset "$uninstall_app" app
  snapshot_uninstall_asset "$uninstall_agent" launch-agent
  snapshot_uninstall_asset "$HELPER_PATH" helper
  snapshot_uninstall_asset "$SUDOERS_PATH" sudoers
  snapshot_uninstall_asset "$uninstall_receipt" receipt
}
commit_uninstall_transaction() {
  uninstall_committed=true
  priv /bin/rm -rf "$uninstall_journal"
  uninstall_journal=""
}
cleanup() {
  local exit_status=$?
  trap - EXIT INT TERM HUP
  [[ "$uninstall_committed" == true ]] || rollback_uninstall || true
  release_lifecycle_lock || true
  exit "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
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
  [[ "$stored" == "$(receipt_contents "$transaction_id")" ]]
}
package_receipt_contents() {
  local installed_user="$1" installed_uid="$2"
  print -r -- "format=Capsomnia-package-install-v1"
  print -r -- "user=$installed_user"
  print -r -- "uid=$installed_uid"
  print -r -- "app_path=$(canonical_path "$SYSTEM_APP_BUNDLE")"
  print -r -- "app_type=$(asset_kind "$SYSTEM_APP_BUNDLE")"
  print -r -- "app_metadata=$(asset_metadata "$SYSTEM_APP_BUNDLE")"
  print -r -- "app_tree_sha256=$(tree_hash "$SYSTEM_APP_BUNDLE")"
  print -r -- "launch_agent_path=$(canonical_path "$SYSTEM_LAUNCH_AGENT")"
  print -r -- "launch_agent_type=$(asset_kind "$SYSTEM_LAUNCH_AGENT")"
  print -r -- "launch_agent_metadata=$(asset_metadata "$SYSTEM_LAUNCH_AGENT")"
  print -r -- "launch_agent_sha256=$(file_hash "$SYSTEM_LAUNCH_AGENT")"
  print -r -- "helper_path=$(canonical_path "$HELPER_PATH")"
  print -r -- "helper_type=$(asset_kind "$HELPER_PATH")"
  print -r -- "helper_metadata=$(asset_metadata "$HELPER_PATH")"
  print -r -- "helper_sha256=$(file_hash "$HELPER_PATH")"
  print -r -- "sudoers_path=$(canonical_path "$SUDOERS_PATH")"
  print -r -- "sudoers_type=$(asset_kind "$SUDOERS_PATH")"
  print -r -- "sudoers_metadata=$(asset_metadata "$SUDOERS_PATH")"
  print -r -- "sudoers_sha256=$(file_hash "$SUDOERS_PATH")"
}
package_receipt_matches() {
  directory_asset "$SYSTEM_APP_BUNDLE" && regular_asset "$SYSTEM_LAUNCH_AGENT" && regular_asset "$HELPER_PATH" && regular_asset "$SUDOERS_PATH" && regular_asset "$PACKAGE_RECEIPT_PATH" || return 1
  [[ -n "$TEST_ROOT" || "$(priv /usr/bin/stat -f '%u:%g:%Lp' "$PACKAGE_RECEIPT_PATH")" == "0:0:644" ]] || return 1
  local stored installed_user installed_uid
  stored="$(priv /bin/cat "$PACKAGE_RECEIPT_PATH")"
  installed_user="$(print -r -- "$stored" | /usr/bin/awk -F= '$1 == "user" { print $2; exit }')"
  installed_uid="$(print -r -- "$stored" | /usr/bin/awk -F= '$1 == "uid" { print $2; exit }')"
  [[ -n "$installed_user" && "$installed_user" != *[!A-Za-z0-9._-]* ]] || return 1
  [[ -n "$installed_uid" && "$installed_uid" != *[!0-9]* ]] || return 1
  [[ "$stored" == "$(package_receipt_contents "$installed_user" "$installed_uid")" ]]
}
pmset_state() { if [[ -n "$TEST_ROOT" ]]; then capsomnia-pmset-get; else /usr/bin/pmset -g; fi }
set_sleep_off() { if [[ -n "$TEST_ROOT" ]]; then capsomnia-pmset-off; else priv /usr/bin/pmset -a disablesleep 0; fi }
restore_normal_sleep() {
  if [[ -n "$TEST_ROOT" ]]; then
    set_sleep_off || return 1
  elif [[ -x "$HELPER_PATH" && ! -L "$HELPER_PATH" ]]; then
    priv "$HELPER_PATH" off || set_sleep_off || return 1
  else
    set_sleep_off || return 1
  fi
  pmset_state | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'
}

# Package mode is determined by the executing resource path, never by a caller-supplied mode.
SCRIPT_PATH="${0:A}"
PACKAGE_RESOURCE_PATH="${SYSTEM_APP_BUNDLE:A}/Contents/Resources/uninstall.sh"
priv /usr/bin/install -d -o root -g wheel -m 0755 "$RECEIPT_DIR"
acquire_lifecycle_lock || fail "Another Capsomnia install or uninstall is active; no managed files were changed."
if [[ "$SCRIPT_PATH" == "$PACKAGE_RESOURCE_PATH" ]]; then
  [[ ! -e "$RECEIPT_PATH" && ! -L "$RECEIPT_PATH" ]] || fail "Refusing to uninstall package assets: a source ownership receipt is present."
  package_receipt_matches || fail "Refusing to uninstall package assets: package ownership cannot be proven for every target."
  uninstall_app="$SYSTEM_APP_BUNDLE"
  uninstall_agent="$SYSTEM_LAUNCH_AGENT"
  uninstall_receipt="$PACKAGE_RECEIPT_PATH"
  prepare_uninstall_transaction
  launchctl bootout "gui/$CURRENT_UID" "$SYSTEM_LAUNCH_AGENT" 2>/dev/null || true
  stop_process
  [[ "$(observe_process_running)" == false ]] || fail "Could not verify that Capsomnia stopped; package assets were preserved."
  restore_normal_sleep || fail "Could not verify SleepDisabled=0; package assets were preserved."
  inject uninstall-launch-agent || fail "Injected package LaunchAgent removal failure."
  priv /bin/rm -f "$SYSTEM_LAUNCH_AGENT"
  inject uninstall-helper || fail "Injected package helper removal failure."
  priv /bin/rm -f "$HELPER_PATH"
  inject uninstall-sudoers || fail "Injected package sudoers removal failure."
  priv /bin/rm -f "$SUDOERS_PATH"
  inject uninstall-app || fail "Injected package app removal failure."
  priv /bin/rm -rf "$SYSTEM_APP_BUNDLE"
  inject uninstall-receipt || fail "Injected package receipt removal failure."
  priv /bin/rm -f "$PACKAGE_RECEIPT_PATH"
  commit_uninstall_transaction
  echo "Uninstalled $APP_NAME package."
  exit 0
fi

receipt_matches || fail "Refusing to uninstall source assets: source ownership cannot be proven for every target."
uninstall_app="$APP_BUNDLE"
uninstall_agent="$LAUNCH_AGENT"
uninstall_receipt="$RECEIPT_PATH"
prepare_uninstall_transaction
launchctl bootout "gui/$CURRENT_UID" "$LAUNCH_AGENT" 2>/dev/null || true
stop_process
[[ "$(observe_process_running)" == false ]] || fail "Could not verify that Capsomnia stopped; source-owned assets were preserved."
restore_normal_sleep || fail "Could not verify SleepDisabled=0; source-owned assets were preserved."
inject uninstall-launch-agent || fail "Injected source LaunchAgent removal failure."
/bin/rm -f "$LAUNCH_AGENT"
inject uninstall-app || fail "Injected source app removal failure."
/bin/rm -rf "$APP_BUNDLE"
inject uninstall-helper || fail "Injected source helper removal failure."
priv /bin/rm -f "$HELPER_PATH"
inject uninstall-sudoers || fail "Injected source sudoers removal failure."
priv /bin/rm -f "$SUDOERS_PATH"
inject uninstall-receipt || fail "Injected source receipt removal failure."
priv /bin/rm -f "$RECEIPT_PATH"
commit_uninstall_transaction
echo "Uninstalled $APP_NAME source install."
