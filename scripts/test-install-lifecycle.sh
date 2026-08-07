#!/bin/zsh
# Non-privileged lifecycle regression harness. Run manually on macOS; it never addresses real system paths.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap '/bin/rm -rf "$work"' EXIT
fixture="$work/root"; shim="$work/shim"; built="$work/Capsomnia.app"
mkdir -p "$fixture" "$shim" "$built/Contents/MacOS" "$built/Contents/Resources"
runtime_loaded="$work/runtime-loaded"; runtime_disabled="$work/runtime-disabled"; runtime_running="$work/runtime-running"
print 0 > "$runtime_loaded"; print 0 > "$runtime_disabled"; print 0 > "$runtime_running"
cat > "$built/Contents/MacOS/Capsomnia" <<EOF
#!/bin/sh
[ "\${CAPSOMNIA_TEST_OPEN_FAIL:-}" = 1 ] && exit 2
echo 1 > "$runtime_running"
exit 0
EOF
chmod +x "$built/Contents/MacOS/Capsomnia"
/bin/cp "$ROOT_DIR/scripts/uninstall.sh" "$built/Contents/Resources/uninstall.sh"
chmod +x "$built/Contents/Resources/uninstall.sh"
cat > "$shim/launchctl" <<EOF
#!/bin/sh
[ "\${CAPSOMNIA_TEST_LAUNCHCTL_UNKNOWN:-}" = 1 ] && exit 2
[ -n "\${CAPSOMNIA_TEST_LAUNCHCTL_FAIL_COMMAND:-}" ] && [ "\${CAPSOMNIA_TEST_LAUNCHCTL_FAIL_COMMAND}" = "\$1" ] && exit 2
case "\$1" in
  print)
    [ "\$(cat "$runtime_loaded")" = 1 ] && exit 0
    exit 113
    ;;
  print-disabled)
    if [ "\$(cat "$runtime_disabled")" = 1 ]; then
      echo '"com.github.fuji-mak.capsomnia" => true'
    else
      echo '"com.github.fuji-mak.capsomnia" => false'
    fi
    ;;
  bootout)
    echo 0 > "$runtime_loaded"
    echo 0 > "$runtime_running"
    ;;
  bootstrap)
    echo 1 > "$runtime_loaded"
    echo 1 > "$runtime_running"
    ;;
  enable) echo 0 > "$runtime_disabled" ;;
  disable) echo 1 > "$runtime_disabled" ;;
  asuser)
    shift 2
    if [ "\$1" = /usr/bin/sudo ]; then shift 3; fi
    "\$@"
    exit \$?
    ;;
esac
exit 0
EOF
chmod +x "$shim/launchctl"
cat > "$shim/pgrep" <<EOF
#!/bin/sh
[ "\${CAPSOMNIA_TEST_PGREP_UNKNOWN:-}" = 1 ] && exit 2
[ "\$(cat "$runtime_running")" = 1 ]
EOF
chmod +x "$shim/pgrep"
cat > "$shim/pkill" <<EOF
#!/bin/sh
echo 0 > "$runtime_running"
exit 0
EOF
chmod +x "$shim/pkill"
sleep_state="$work/sleep-state"
print 0 > "$sleep_state"
cat > "$shim/capsomnia-pmset-get" <<EOF
#!/bin/sh
if [ "\${CAPSOMNIA_TEST_PMSET_OUTPUT+x}" = x ]; then
  printf '%s\n' "\$CAPSOMNIA_TEST_PMSET_OUTPUT"
else
  echo " SleepDisabled        \$(cat "$sleep_state")"
fi
EOF
chmod +x "$shim/capsomnia-pmset-get"
cat > "$shim/capsomnia-pmset-off" <<EOF
#!/bin/sh
[ "\${CAPSOMNIA_TEST_SLEEP_OFF_FAIL:-}" = 1 ] && exit 1
echo 0 > "$sleep_state"
EOF
chmod +x "$shim/capsomnia-pmset-off"
cat > "$shim/capsomnia-pmset-on" <<EOF
#!/bin/sh
echo 1 > "$sleep_state"
EOF
chmod +x "$shim/capsomnia-pmset-on"
cat > "$shim/pmset" <<EOF
#!/bin/sh
if [ "\$1" = "-a" ] && [ "\$2" = "disablesleep" ] && [ "\$3" = "0" ]; then
  echo 0 > "$sleep_state"
  exit 0
fi
if [ "\$1" = "-g" ]; then
  echo " SleepDisabled        \$(cat "$sleep_state")"
  exit 0
fi
exit 2
EOF
chmod +x "$shim/pmset"
run_install() { CAPSOMNIA_TEST_ROOT="$fixture" CAPSOMNIA_TEST_BUILT_APP="$built" PATH="$shim:$PATH" "$ROOT_DIR/scripts/install.sh" "$@"; }
assert_empty_targets() {
  [[ ! -e "$fixture/home/Applications/Capsomnia.app" ]] || return 1
  [[ ! -e "$fixture/home/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist" ]] || return 1
  [[ ! -e "$fixture/Library/PrivilegedHelperTools/capsomnia-pmset" ]] || return 1
  [[ ! -e "$fixture/etc/sudoers.d/capsomnia" ]] || return 1
  [[ ! -e "$fixture/Library/Application Support/Capsomnia/source-install.receipt" ]] || return 1
  "$shim/capsomnia-pmset-get" | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'
}
unsafe_journal_dir() {
  local marker
  marker="$(/usr/bin/find "$fixture/Library/Application Support/Capsomnia/transactions" -name rollback-unverified -print | /usr/bin/head -n 1)"
  [[ -n "$marker" ]] || return 1
  print -r -- "${marker:h}"
}
assert_unsafe_terminal() {
  local output="$1" dir
  dir="$(unsafe_journal_dir)" || return 1
  /usr/bin/grep -q '^Install rollback could not be verified\. Recovery ID: ' "$output"
  /usr/bin/grep -q '^Recovery: /usr/bin/sudo /usr/bin/pmset -a disablesleep 0; /usr/bin/pmset -g | /usr/bin/grep SleepDisabled$' "$output"
  /usr/bin/find "$dir" -name 'transaction-*' -print | /usr/bin/grep -q .
  /usr/bin/find "$dir" -name 'recovery-*' -print | /usr/bin/grep -q .
  [[ -e "$dir/rollback-started" ]] || return 1
}
reset_unsafe_fixture() {
  print 0 > "$sleep_state"
  "$shim/capsomnia-pmset-get" | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'
  /bin/rm -rf "$fixture"
  mkdir -p "$fixture"
}
assert_unsafe_uninstall_terminal() {
  local output="$1" require_snapshots="${2:-false}" marker dir name
  /usr/bin/grep -q '^Uninstall rollback could not be verified\. Recovery ID: ' "$output"
  /usr/bin/grep -q '^Recovery: sudo pmset -a disablesleep 0; verify managed assets against the retained snapshots before retrying\.$' "$output"
  marker="$(/usr/bin/find "$fixture/Library/Application Support/Capsomnia/uninstall-transactions" -name rollback-unverified -print | /usr/bin/head -n 1)"
  [[ -n "$marker" ]] || return 1
  dir="${marker:h}"
  /usr/bin/find "$dir" -name 'transaction-*' -print | /usr/bin/grep -q .
  if [[ "$require_snapshots" == true ]]; then
    for name in app launch-agent helper sudoers receipt; do
      [[ -e "$dir/pre-$name-snapshot-complete" ]] || return 1
      [[ -e "$dir/pre-$name-present" || -e "$dir/pre-$name-absent" ]] || return 1
      if [[ -e "$dir/pre-$name-present" ]]; then
        [[ -e "$dir/$name" && -s "$dir/pre-$name-sha256" ]] || return 1
        local actual_snapshot_hash=""
        if [[ -d "$dir/$name" && ! -L "$dir/$name" ]]; then
          actual_snapshot_hash="$(fixture_tree_hash "$dir/$name")" || return 1
        else
          actual_snapshot_hash="$(fixture_file_hash "$dir/$name")" || return 1
        fi
        [[ "$actual_snapshot_hash" == "$(<"$dir/pre-$name-sha256")" ]] || return 1
      fi
    done
  fi
}
assert_runtime_unknown() {
  local output="$1" marker dir
  /usr/bin/grep -q '^Install runtime state could not be observed\. Recovery ID: ' "$output"
  marker="$(/usr/bin/find "$fixture/Library/Application Support/Capsomnia/transactions" -name runtime-observation-unverified -print | /usr/bin/head -n 1)"
  [[ -n "$marker" ]] || return 1
  dir="${marker:h}"
  /usr/bin/find "$dir" -name 'transaction-*' -print | /usr/bin/grep -q .
  [[ ! -e "$dir/state-mutating" ]] || return 1
  assert_empty_targets
}
fixture_file_hash() { /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'; }
fixture_asset_kind() { /usr/bin/stat -f %HT "$1"; }
fixture_asset_metadata() { /usr/bin/stat -f '%u:%g:%Lp' "$1"; }
fixture_tree_hash() {
  local root="${1:A}" path relative kind metadata digest
  {
    while IFS= read -r path; do
      relative="${path#$root/}"
      if [[ "$path" == "$root" ]]; then relative=.; fi
      kind="$(fixture_asset_kind "$path")"
      metadata="$(fixture_asset_metadata "$path")"
      digest=-
      if [[ -f "$path" ]]; then digest="$(fixture_file_hash "$path")"; fi
      print -r -- "$relative	$kind	$metadata	$digest"
    done < <(/usr/bin/find -s "$root" -print)
  } | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}
write_package_receipt() {
  local app="$fixture/Applications/Capsomnia.app"
  local agent="$fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
  local helper="$fixture/Library/PrivilegedHelperTools/capsomnia-pmset"
  local sudoers="$fixture/etc/sudoers.d/capsomnia"
  local receipt="$fixture/Library/Application Support/Capsomnia/package-install.receipt"
  mkdir -p "${receipt:h}"
  {
    print -r -- "format=Capsomnia-package-install-v1"
    print -r -- "user=$(/usr/bin/id -un)"
    print -r -- "uid=$(/usr/bin/id -u)"
    print -r -- "app_path=${app:A}"
    print -r -- "app_type=$(fixture_asset_kind "$app")"
    print -r -- "app_metadata=$(fixture_asset_metadata "$app")"
    print -r -- "app_tree_sha256=$(fixture_tree_hash "$app")"
    print -r -- "launch_agent_path=${agent:A}"
    print -r -- "launch_agent_type=$(fixture_asset_kind "$agent")"
    print -r -- "launch_agent_metadata=$(fixture_asset_metadata "$agent")"
    print -r -- "launch_agent_sha256=$(fixture_file_hash "$agent")"
    print -r -- "helper_path=${helper:A}"
    print -r -- "helper_type=$(fixture_asset_kind "$helper")"
    print -r -- "helper_metadata=$(fixture_asset_metadata "$helper")"
    print -r -- "helper_sha256=$(fixture_file_hash "$helper")"
    print -r -- "sudoers_path=${sudoers:A}"
    print -r -- "sudoers_type=$(fixture_asset_kind "$sudoers")"
    print -r -- "sudoers_metadata=$(fixture_asset_metadata "$sudoers")"
    print -r -- "sudoers_sha256=$(fixture_file_hash "$sudoers")"
  } > "$receipt"
}
setup_package_fixture() {
  mkdir -p "$fixture/Applications/Capsomnia.app/Contents/Resources" "$fixture/Library/LaunchAgents" "$fixture/Library/PrivilegedHelperTools" "$fixture/etc/sudoers.d"
  /bin/cp "$ROOT_DIR/scripts/uninstall.sh" "$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
  chmod +x "$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
  print agent > "$fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
  /bin/cp "$ROOT_DIR/.build/release/capsomnia-pmset" "$fixture/Library/PrivilegedHelperTools/capsomnia-pmset"
  print sudoers > "$fixture/etc/sudoers.d/capsomnia"
  write_package_receipt
}
assert_package_removed() {
  [[ ! -e "$fixture/Applications/Capsomnia.app" ]] || return 1
  [[ ! -e "$fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist" ]] || return 1
  [[ ! -e "$fixture/Library/PrivilegedHelperTools/capsomnia-pmset" ]] || return 1
  [[ ! -e "$fixture/etc/sudoers.d/capsomnia" ]] || return 1
  [[ ! -e "$fixture/Library/Application Support/Capsomnia/package-install.receipt" ]] || return 1
}
fixture_state_digest() {
  /usr/bin/find -s "$fixture" \( -type f -o -type l \) -print | while IFS= read -r path; do
    print -r -- "${path#$fixture/}	$(/usr/bin/stat -f '%HT:%u:%g:%Lp' "$path")	$(if [[ -f "$path" && ! -L "$path" ]]; then fixture_file_hash "$path"; else print -; fi)"
  done | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}
runtime_state_digest() {
  print -r -- "$(<"$runtime_loaded"):$(<"$runtime_disabled"):$(<"$runtime_running")"
}

# Live lifecycle locks reject overlap and recover a dead-owner lock.
mkdir -p "$fixture/Library/Application Support/Capsomnia/lifecycle.lock"
print $$ > "$fixture/Library/Application Support/Capsomnia/lifecycle.lock/pid"
if run_install; then print -u2 'live lifecycle lock was ignored'; exit 1; fi
/bin/rm -rf "$fixture/Library/Application Support/Capsomnia/lifecycle.lock"
mkdir -p "$fixture/Library/Application Support/Capsomnia/lifecycle.lock"
print 999999 > "$fixture/Library/Application Support/Capsomnia/lifecycle.lock/pid"
run_install
CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/home/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
assert_empty_targets
/bin/rm -rf "$fixture"; mkdir -p "$fixture"

# Foreign global state is rejected before replacement.
mkdir -p "$fixture/Library/PrivilegedHelperTools"; print foreign > "$fixture/Library/PrivilegedHelperTools/capsomnia-pmset"
if run_install; then print -u2 'foreign state was accepted'; exit 1; fi
[[ "$(<"$fixture/Library/PrivilegedHelperTools/capsomnia-pmset")" == foreign ]] || exit 1
/bin/rm -rf "$fixture"; mkdir -p "$fixture"

# Unknown launchd or process observations stop before mutation and retain diagnostic evidence.
for observation in launchctl pgrep; do
  observation_output="$work/unknown-$observation.log"
  if [[ "$observation" == launchctl ]]; then
    if CAPSOMNIA_TEST_LAUNCHCTL_UNKNOWN=1 run_install >"$observation_output" 2>&1; then exit 1; fi
  else
    if CAPSOMNIA_TEST_PGREP_UNKNOWN=1 run_install >"$observation_output" 2>&1; then exit 1; fi
  fi
  assert_runtime_unknown "$observation_output"
  /bin/rm -rf "$fixture"; mkdir -p "$fixture"
done

# Each injected mutation failure must roll back the empty pre-state. rollback injection retains evidence.
# Classification: every case in this loop is recoverable; product rollback must restore the empty pre-state and SleepDisabled=0.
for step in app after-app authorization helper after-helper sudoers after-sudoers launch-agent after-launch-agent receipt after-receipt; do
  if CAPSOMNIA_TEST_FAIL_STEP="$step" run_install; then print -u2 "failure step succeeded: $step"; exit 1; fi
  assert_empty_targets
  /bin/rm -rf "$fixture"; mkdir -p "$fixture"
done

# Missing and malformed pmset observations fail closed and retain complete unsafe evidence.
# Classification: every case in this loop is unsafe/unverified; capture retained product evidence before fixture-owner reset.
for pmset_case in missing malformed; do
  unsafe_output="$work/unsafe-pmset-$pmset_case.log"
  if [[ "$pmset_case" == missing ]]; then pmset_output=''; else pmset_output='unexpected pmset output'; fi
  if CAPSOMNIA_TEST_PMSET_OUTPUT="$pmset_output" run_install >"$unsafe_output" 2>&1; then print -u2 'invalid pmset output was accepted'; exit 1; fi
  assert_unsafe_terminal "$unsafe_output"
  reset_unsafe_fixture
done

# SIGINT and SIGTERM during mutation run the same verified rollback path.
# Classification: signal cases are recoverable; product rollback must restore the empty pre-state and SleepDisabled=0.
for signal in INT TERM; do
  env CAPSOMNIA_TEST_ROOT="$fixture" CAPSOMNIA_TEST_BUILT_APP="$built" CAPSOMNIA_TEST_PAUSE_STEP=after-app PATH="$shim:$PATH" "$ROOT_DIR/scripts/install.sh" >"$work/signal-$signal.log" 2>&1 &
  install_pid=$!
  ready=false
  for _ in {1..100}; do
    if /usr/bin/find "$fixture/Library/Application Support/Capsomnia/transactions" -name pause-after-app-ready -print 2>/dev/null | /usr/bin/grep -q .; then ready=true; break; fi
    /bin/sleep 0.05
  done
  [[ "$ready" == true ]] || { /bin/kill -TERM "$install_pid" 2>/dev/null || true; exit 1; }
  /bin/kill -"$signal" "$install_pid"
  if wait "$install_pid"; then print -u2 "$signal install unexpectedly succeeded"; exit 1; fi
  assert_empty_targets
  /bin/rm -rf "$fixture"; mkdir -p "$fixture"
done

# A snapshot failure occurs before mutation, preserves an existing healthy install, and retains recovery evidence.
# Classification: snapshot failure is unsafe/unverified because a complete rollback snapshot is unavailable.
run_install
receipt_before="$(<"$fixture/Library/Application Support/Capsomnia/source-install.receipt")"
snapshot_output="$work/unsafe-snapshot-app.log"
if CAPSOMNIA_TEST_FAIL_STEP=snapshot-app run_install >"$snapshot_output" 2>&1; then print -u2 'snapshot failure succeeded'; exit 1; fi
[[ -x "$fixture/home/Applications/Capsomnia.app/Contents/MacOS/Capsomnia" ]] || exit 1
[[ "$(<"$fixture/Library/Application Support/Capsomnia/source-install.receipt")" == "$receipt_before" ]] || exit 1
assert_unsafe_terminal "$snapshot_output"
reset_unsafe_fixture

# Provenance drift is rejected without overwriting the changed asset.
run_install
print '<!-- drift -->' >> "$fixture/home/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
if run_install; then print -u2 'provenance drift was accepted'; exit 1; fi
/usr/bin/grep -q 'drift' "$fixture/home/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
/bin/rm -rf "$fixture"; mkdir -p "$fixture"

# Unknown uninstall launchd/process observations are unsafe pre-mutation terminals with retained diagnostics.
for mode in source package; do
  for observation in launchctl pgrep; do
    /bin/rm -rf "$fixture"; mkdir -p "$fixture"
    if [[ "$mode" == source ]]; then
      run_install
      uninstall_script="$fixture/home/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
    else
      setup_package_fixture
      uninstall_script="$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
    fi
    observation_output="$work/unknown-uninstall-$mode-$observation.log"
    if [[ "$observation" == launchctl ]]; then
      if CAPSOMNIA_TEST_LAUNCHCTL_UNKNOWN=1 CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$uninstall_script" >"$observation_output" 2>&1; then exit 1; fi
    else
      if CAPSOMNIA_TEST_PGREP_UNKNOWN=1 CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$uninstall_script" >"$observation_output" 2>&1; then exit 1; fi
    fi
    assert_unsafe_uninstall_terminal "$observation_output"
  done
done
/bin/rm -rf "$fixture"; mkdir -p "$fixture"
# A healthy install and update produce a matching v3 receipt, and source uninstall removes only source assets.
run_install
/usr/bin/grep -q '^format=Capsomnia-source-install-v3$' "$fixture/Library/Application Support/Capsomnia/source-install.receipt"
/usr/bin/grep -q "^$(/usr/bin/id -un) ALL=(root) NOPASSWD: $fixture/Library/PrivilegedHelperTools/capsomnia-pmset on, $fixture/Library/PrivilegedHelperTools/capsomnia-pmset off, $fixture/Library/PrivilegedHelperTools/capsomnia-pmset display-sleep$" "$fixture/etc/sudoers.d/capsomnia"
# Classification: these source-uninstall mutation failures are recoverable; assert the immediate rollback before any repair.
source_state_before="$(fixture_state_digest)"
source_runtime_before="$(runtime_state_digest)"
for failure in uninstall-launch-agent uninstall-app uninstall-helper uninstall-sudoers uninstall-receipt; do
  if CAPSOMNIA_TEST_FAIL_STEP="$failure" CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/home/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"; then exit 1; fi
  [[ "$(fixture_state_digest)" == "$source_state_before" ]] || exit 1
  [[ "$(runtime_state_digest)" == "$source_runtime_before" ]] || exit 1
  "$shim/capsomnia-pmset-get" | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'
done
# Exercise prior-disabled restoration independently.
print 1 > "$runtime_disabled"
disabled_state_before="$(runtime_state_digest)"
if CAPSOMNIA_TEST_FAIL_STEP=uninstall-helper CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/home/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"; then exit 1; fi
[[ "$(runtime_state_digest)" == "$disabled_state_before" ]] || exit 1
print 0 > "$runtime_disabled"
CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/home/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
assert_empty_targets
/bin/rm -rf "$fixture"
mkdir -p "$fixture"
# Backup-restore and rollback-operation failures are unsafe terminals with retained evidence.
# Classification: these install rollback failures are unsafe/unverified; capture evidence before fixture-owner reset.
for failure in 'helper,restore-app' 'helper,rollback'; do
  unsafe_output="$work/unsafe-${failure//,/-}.log"
  if CAPSOMNIA_TEST_FAIL_STEP="$failure" run_install >"$unsafe_output" 2>&1; then exit 1; fi
  assert_unsafe_terminal "$unsafe_output"
  reset_unsafe_fixture
done
# Unsafe rollback retains product evidence before a separately controlled host reset.
unsafe_output="$work/unsafe-recovery.log"
if CAPSOMNIA_TEST_UNSAFE_SLEEP=1 CAPSOMNIA_TEST_FAIL_STEP=helper,rollback-sleep run_install >"$unsafe_output" 2>&1; then exit 1; fi
assert_unsafe_terminal "$unsafe_output"
unsafe_dir="$(unsafe_journal_dir)"
[[ -e "$unsafe_dir/pre-app-snapshot-complete" ]] || exit 1
[[ -e "$unsafe_dir/before-app" && -e "$unsafe_dir/after-app" && -e "$unsafe_dir/before-helper" ]] || exit 1
[[ "$(<"$sleep_state")" == 1 ]] || exit 1

# This reset is fixture-owner teardown, not product success evidence.
reset_unsafe_fixture

# Package mode requires a matching package receipt and rejects collision, drift, and symlinks.
# Package preinstall provenance policy is embedded in the generated script: foreign targets require an exact package receipt.
package_script="$work/package-preinstall"
package_root="$work/package-build"
SKIP_SIGNING=true "$ROOT_DIR/scripts/build-pkg.sh" "$package_root" >/dev/null
/usr/sbin/pkgutil --expand "$package_root/Capsomnia-2.0.4-unsigned.pkg" "$work/package-expanded"
/bin/cp "$work/package-expanded/Scripts/preinstall" "$package_script"
/usr/bin/grep -q 'existing managed paths are foreign or have drifted' "$package_script"
/usr/bin/grep -q 'package_receipt_matches' "$package_script"
package_postinstall="$work/package-expanded/Scripts/postinstall"
/usr/bin/grep -q 'postinstall_committed=false' "$package_postinstall"
early_trap_line="$(/usr/bin/grep -n '^trap early_cleanup EXIT$' "$package_postinstall" | /usr/bin/cut -d: -f1)"
first_payload_mutation_line="$(/usr/bin/grep -n '/usr/sbin/chown root:wheel "\$HELPER_PATH"' "$package_postinstall" | /usr/bin/cut -d: -f1)"
[[ -n "$early_trap_line" && -n "$first_payload_mutation_line" ]]
[[ "$early_trap_line" -lt "$first_payload_mutation_line" ]]
/usr/bin/grep -q '^early_cleanup_active=false$' "$package_postinstall"
full_trap_line="$(/usr/bin/grep -n '^trap cleanup EXIT$' "$package_postinstall" | /usr/bin/cut -d: -f1)"
handoff_line="$(/usr/bin/grep -n '^early_cleanup_active=false$' "$package_postinstall" | /usr/bin/cut -d: -f1)"
[[ -n "$full_trap_line" && -n "$handoff_line" ]]
[[ "$full_trap_line" -lt "$handoff_line" ]]
/usr/bin/grep -q 'ditto.*rollback_dir/sudoers' "$package_postinstall"
/usr/bin/grep -q 'ditto.*rollback_dir/package-install.receipt' "$package_postinstall"
/usr/bin/grep -q 'launchctl bootstrap' "$package_postinstall"
/usr/bin/grep -q 'launchctl print' "$package_postinstall"
/usr/bin/grep -q 'postinstall_committed=true' "$package_postinstall"
/usr/bin/grep -q 'restored_package_matches || rollback_bad=true' "$package_postinstall"
! /usr/bin/grep -q 'LEGACY_HELPER_PATH\|legacy_user_agent' "$package_postinstall"
rollback_function="$(/usr/bin/sed -n '/^cleanup() {$/,/^trap cleanup EXIT$/p' "$package_postinstall" | /usr/bin/sed '$d' | /usr/bin/sed 's#/bin/launchctl#$shim/launchctl#g; s#/usr/bin/pgrep#$shim/pgrep#g; s#/usr/bin/open#$built/Contents/MacOS/Capsomnia#g; s#/usr/bin/pmset#$shim/pmset#g; s#"/Applications/\$APP_NAME.app"#"$rollback_fixture/Applications/\$APP_NAME.app"#g')"
for prior in present absent; do
  rollback_fixture="$work/postinstall-rollback-$prior"
  rollback_dir="$rollback_fixture/backup"
  LOCK_DIR="$rollback_fixture/Library/Application Support/Capsomnia/lifecycle.lock"
  mkdir -p "$LOCK_DIR"
  SUDOERS_PATH="$rollback_fixture/etc/sudoers.d/capsomnia"
  PACKAGE_RECEIPT_PATH="$rollback_fixture/Library/Application Support/Capsomnia/package-install.receipt"
  sudoers_tmp="$rollback_fixture/sudoers.tmp"
  HELPER_PATH="$rollback_fixture/Library/PrivilegedHelperTools/capsomnia-pmset"
  SYSTEM_LAUNCH_AGENT="$rollback_fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
  TEST_APP_PATH="$rollback_fixture/Applications/Capsomnia.app"
  mkdir -p "$rollback_dir" "${SUDOERS_PATH:h}" "${PACKAGE_RECEIPT_PATH:h}"
  mkdir -p "$TEST_APP_PATH" "${HELPER_PATH:h}" "${SYSTEM_LAUNCH_AGENT:h}"
  print new-app > "$TEST_APP_PATH/new"
  print new-agent > "$SYSTEM_LAUNCH_AGENT"
  print new-helper > "$HELPER_PATH"
  print new-sudoers > "$SUDOERS_PATH"
  print new-receipt > "$PACKAGE_RECEIPT_PATH"
  print temporary > "$sudoers_tmp"
  if [[ "$prior" == present ]]; then
    print old-sudoers > "$rollback_dir/sudoers"
    print old-receipt > "$rollback_dir/package-install.receipt"
    mkdir -p "$rollback_dir/app"
    print old-app > "$rollback_dir/app/old"
    print old-agent > "$rollback_dir/launch-agent"
    print old-helper > "$rollback_dir/helper"
    prior_package_present=true
    sudoers_was_present=true
    receipt_was_present=true
    prior_loaded=true
    prior_disabled=true
    prior_running=true
  else
    sudoers_was_present=false
    receipt_was_present=false
    prior_loaded=false
    prior_disabled=false
    prior_running=false
    prior_package_present=false
  fi
  postinstall_committed=false
  print 0 > "$runtime_loaded"
  print 0 > "$runtime_disabled"
  print 0 > "$runtime_running"
  console_uid="$(/usr/bin/id -u)"
  console_user="$(/usr/bin/id -un)"
  SYSTEM_LAUNCH_AGENT="$rollback_fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
  LABEL=com.github.fuji-mak.capsomnia
  APP_NAME=Capsomnia
  ( eval "$rollback_function"; restored_package_matches() { [[ -e "$TEST_APP_PATH/old" && "$(<"$SYSTEM_LAUNCH_AGENT")" == old-agent && "$(<"$HELPER_PATH")" == old-helper && "$(<"$SUDOERS_PATH")" == old-sudoers && "$(<"$PACKAGE_RECEIPT_PATH")" == old-receipt ]]; }; cleanup )
  if [[ "$prior" == present ]]; then
    [[ "$(<"$SUDOERS_PATH")" == old-sudoers && "$(<"$PACKAGE_RECEIPT_PATH")" == old-receipt ]] || exit 1
    [[ -e "$TEST_APP_PATH/old" && "$(<"$SYSTEM_LAUNCH_AGENT")" == old-agent && "$(<"$HELPER_PATH")" == old-helper ]] || exit 1
    [[ "$(runtime_state_digest)" == "1:1:1" ]] || exit 1
  else
    [[ ! -e "$SUDOERS_PATH" && ! -e "$PACKAGE_RECEIPT_PATH" && ! -e "$TEST_APP_PATH" && ! -e "$SYSTEM_LAUNCH_AGENT" && ! -e "$HELPER_PATH" ]] || exit 1
    [[ "$(runtime_state_digest)" == "0:0:0" ]] || exit 1
  fi
done
for failure_case in bootstrap enable disable print asuser pgrep-observation; do
  rollback_fixture="$work/postinstall-failure-$failure_case"
  rollback_dir="$rollback_fixture/backup"
  LOCK_DIR="$rollback_fixture/Library/Application Support/Capsomnia/lifecycle.lock"
  mkdir -p "$LOCK_DIR"
  SUDOERS_PATH="$rollback_fixture/etc/sudoers.d/capsomnia"
  PACKAGE_RECEIPT_PATH="$rollback_fixture/Library/Application Support/Capsomnia/package-install.receipt"
  sudoers_tmp="$rollback_fixture/sudoers.tmp"
  HELPER_PATH="$rollback_fixture/Library/PrivilegedHelperTools/capsomnia-pmset"
  SYSTEM_LAUNCH_AGENT="$rollback_fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
  TEST_APP_PATH="$rollback_fixture/Applications/Capsomnia.app"
  mkdir -p "$rollback_dir" "${SUDOERS_PATH:h}" "${PACKAGE_RECEIPT_PATH:h}"
  mkdir -p "$TEST_APP_PATH" "${HELPER_PATH:h}" "${SYSTEM_LAUNCH_AGENT:h}"
  print new-app > "$TEST_APP_PATH/new"
  print new-agent > "$SYSTEM_LAUNCH_AGENT"
  print new-helper > "$HELPER_PATH"
  print new-sudoers > "$SUDOERS_PATH"
  print new-receipt > "$PACKAGE_RECEIPT_PATH"
  print temporary > "$sudoers_tmp"
  sudoers_was_present=false
  receipt_was_present=false
  postinstall_committed=false
  prior_package_present=false
  prior_loaded=false
  prior_disabled=false
  prior_running=false
  [[ "$failure_case" == bootstrap || "$failure_case" == asuser ]] && prior_loaded=true
  [[ "$failure_case" == disable ]] && prior_disabled=true
  [[ "$failure_case" == asuser ]] && prior_running=true
  print 0 > "$runtime_loaded"
  print 0 > "$runtime_disabled"
  print 0 > "$runtime_running"
  console_uid="$(/usr/bin/id -u)"
  console_user="$(/usr/bin/id -un)"
  SYSTEM_LAUNCH_AGENT="$rollback_fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
  LABEL=com.github.fuji-mak.capsomnia
  APP_NAME=Capsomnia
  if [[ "$failure_case" == pgrep-observation ]]; then
    ( eval "$rollback_function"; restored_package_matches() { return 0; }; CAPSOMNIA_TEST_PGREP_UNKNOWN=1 cleanup )
  else
    ( eval "$rollback_function"; restored_package_matches() { return 0; }; CAPSOMNIA_TEST_LAUNCHCTL_FAIL_COMMAND="$failure_case" cleanup )
  fi
  [[ -d "$rollback_dir" ]] || exit 1
done

# Classification: package provenance rejection cases are recoverable pre-mutation terminals.
setup_package_fixture
touch "$fixture/Library/Application Support/Capsomnia/source-install.receipt"
if CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"; then exit 1; fi
[[ -e "$fixture/Applications/Capsomnia.app" ]] || exit 1
/bin/rm -f "$fixture/Library/Application Support/Capsomnia/source-install.receipt"

print drift >> "$fixture/Library/PrivilegedHelperTools/capsomnia-pmset"
if CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"; then exit 1; fi
[[ -e "$fixture/Applications/Capsomnia.app" ]] || exit 1
/bin/cp "$ROOT_DIR/.build/release/capsomnia-pmset" "$fixture/Library/PrivilegedHelperTools/capsomnia-pmset"
write_package_receipt

/bin/mv "$fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist" "$fixture/Library/LaunchAgents/owned.plist"
/bin/ln -s "$fixture/Library/LaunchAgents/owned.plist" "$fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
if CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"; then exit 1; fi
/bin/rm -f "$fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
/bin/mv "$fixture/Library/LaunchAgents/owned.plist" "$fixture/Library/LaunchAgents/com.github.fuji-mak.capsomnia.plist"
write_package_receipt

# Classification: these package-uninstall mutation failures are recoverable; assert the immediate rollback before any repair.
package_state_before="$(fixture_state_digest)"
package_runtime_before="$(runtime_state_digest)"
for failure in uninstall-launch-agent uninstall-helper uninstall-sudoers uninstall-app uninstall-receipt; do
  if CAPSOMNIA_TEST_FAIL_STEP="$failure" CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"; then exit 1; fi
  [[ "$(fixture_state_digest)" == "$package_state_before" ]] || exit 1
  [[ "$(runtime_state_digest)" == "$package_runtime_before" ]] || exit 1
  "$shim/capsomnia-pmset-get" | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'
done
# Classification: source and package uninstall restore failures are unsafe/unverified and retain recovery evidence.
for mode in source package; do
  /bin/rm -rf "$fixture"; mkdir -p "$fixture"
  if [[ "$mode" == source ]]; then
    run_install
    uninstall_script="$fixture/home/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
  else
    setup_package_fixture
    uninstall_script="$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
  fi
  unsafe_output="$work/unsafe-uninstall-$mode.log"
  if CAPSOMNIA_TEST_FAIL_STEP='uninstall-helper,restore-app' CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$uninstall_script" >"$unsafe_output" 2>&1; then exit 1; fi
  assert_unsafe_uninstall_terminal "$unsafe_output" true
done
# Missing, malformed, and failed sleep recovery are unsafe/unverified uninstall terminals in both ownership modes.
for mode in source package; do
  for sleep_case in missing malformed off-failure; do
    /bin/rm -rf "$fixture"; mkdir -p "$fixture"
    if [[ "$mode" == source ]]; then
      run_install
      uninstall_script="$fixture/home/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
    else
      setup_package_fixture
      uninstall_script="$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
    fi
    unsafe_output="$work/unsafe-uninstall-$mode-$sleep_case.log"
    case "$sleep_case" in
      missing)
        if CAPSOMNIA_TEST_PMSET_OUTPUT='' CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$uninstall_script" >"$unsafe_output" 2>&1; then exit 1; fi
        ;;
      malformed)
        if CAPSOMNIA_TEST_PMSET_OUTPUT='unexpected pmset output' CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$uninstall_script" >"$unsafe_output" 2>&1; then exit 1; fi
        ;;
      off-failure)
        if CAPSOMNIA_TEST_SLEEP_OFF_FAIL=1 CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$uninstall_script" >"$unsafe_output" 2>&1; then exit 1; fi
        ;;
    esac
    assert_unsafe_uninstall_terminal "$unsafe_output" true
    print 0 > "$sleep_state"
    "$shim/capsomnia-pmset-get" | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'
  done
done
/bin/rm -rf "$fixture"; mkdir -p "$fixture"
setup_package_fixture
CAPSOMNIA_TEST_ROOT="$fixture" PATH="$shim:$PATH" "$fixture/Applications/Capsomnia.app/Contents/Resources/uninstall.sh"
assert_package_removed
