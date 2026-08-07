#!/bin/zsh
set -euo pipefail

APP_NAME="Capsomnia"
LABEL="com.github.fuji-mak.capsomnia"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="${1:-$ROOT_DIR/dist}"
APP_SIGN_ID="${APP_SIGN_ID:-Developer ID Application: Taketo Fujimaki (ZJZ8627852)}"
PKG_SIGN_ID="${PKG_SIGN_ID:-Developer ID Installer: Taketo Fujimaki (ZJZ8627852)}"
SKIP_SIGNING="${SKIP_SIGNING:-false}"
HELPER_PATH="/Library/PrivilegedHelperTools/capsomnia-pmset"
SUDOERS_PATH="/etc/sudoers.d/capsomnia"
export COPYFILE_DISABLE=true
PKGBUILD_FILTERS=(
  --filter '(^|/)\.DS_Store$'
  --filter '(^|/)\.svn($|/)'
  --filter '(^|/)CVS($|/)'
  --filter '(^|/)\._'
)

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/resources/Info.plist")"
WORK_DIR="$(/usr/bin/mktemp -d)"
PAYLOAD_ROOT="$WORK_DIR/payload"
SCRIPTS_DIR="$WORK_DIR/scripts"
COMPONENT_PLIST="$WORK_DIR/components.plist"
BOM_LIST="$WORK_DIR/bom-list.txt"
UNSIGNED_PKG="$DIST_DIR/$APP_NAME-$VERSION-unsigned.pkg"
SANITIZED_UNSIGNED_PKG="$WORK_DIR/$APP_NAME-$VERSION-sanitized-unsigned.pkg"
SIGNED_PKG="$DIST_DIR/$APP_NAME-$VERSION.pkg"

cleanup() {
  /bin/rm -rf "$WORK_DIR"
}
trap cleanup EXIT

/bin/mkdir -p \
  "$DIST_DIR" \
  "$PAYLOAD_ROOT/Applications" \
  "$PAYLOAD_ROOT/Library/LaunchAgents" \
  "$PAYLOAD_ROOT/Library/PrivilegedHelperTools" \
  "$SCRIPTS_DIR"

BUILT_APP="$("$ROOT_DIR/scripts/build-app.sh" "$WORK_DIR/$APP_NAME.app")"
/usr/bin/install -m 0755 \
  "$ROOT_DIR/.build/release/capsomnia-pmset" \
  "$PAYLOAD_ROOT/Library/PrivilegedHelperTools/capsomnia-pmset"
if [[ "$SKIP_SIGNING" != "true" ]]; then
  /usr/bin/codesign --force --options runtime --timestamp --sign "$APP_SIGN_ID" "$BUILT_APP"
  /usr/bin/codesign --verify --deep --strict --verbose=2 "$BUILT_APP"
  /usr/bin/codesign \
    --force \
    --options runtime \
    --timestamp \
    --sign "$APP_SIGN_ID" \
    "$PAYLOAD_ROOT/Library/PrivilegedHelperTools/capsomnia-pmset"
  /usr/bin/codesign \
    --verify \
    --strict \
    --verbose=2 \
    "$PAYLOAD_ROOT/Library/PrivilegedHelperTools/capsomnia-pmset"
fi

/usr/bin/ditto "$BUILT_APP" "$PAYLOAD_ROOT/Applications/$APP_NAME.app"

/bin/cat > "$PAYLOAD_ROOT/Library/LaunchAgents/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>

  <key>AssociatedBundleIdentifiers</key>
  <array>
    <string>$LABEL</string>
  </array>

  <key>ProgramArguments</key>
  <array>
    <string>/Applications/$APP_NAME.app/Contents/MacOS/$APP_NAME</string>
  </array>

  <key>RunAtLoad</key>
  <true/>

  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>

  <key>ThrottleInterval</key>
  <integer>10</integer>
</dict>
</plist>
EOF

/bin/cat > "$SCRIPTS_DIR/preinstall" <<'EOF'
#!/bin/zsh
set -euo pipefail

APP_NAME=Capsomnia
LABEL=com.github.fuji-mak.capsomnia
APP_PATH="/Applications/$APP_NAME.app"
AGENT_PATH="/Library/LaunchAgents/$LABEL.plist"
HELPER_PATH="/Library/PrivilegedHelperTools/capsomnia-pmset"
SUDOERS_PATH="/etc/sudoers.d/capsomnia"
RECEIPT_DIR="/Library/Application Support/Capsomnia"
SOURCE_RECEIPT="$RECEIPT_DIR/source-install.receipt"
PACKAGE_RECEIPT="$RECEIPT_DIR/package-install.receipt"
ROLLBACK_DIR="$RECEIPT_DIR/package-upgrade-rollback"
LOCK_DIR="$RECEIPT_DIR/lifecycle.lock"
preinstall_committed=false
preinstall_cleanup() {
  local exit_status=$?
  trap - EXIT INT TERM HUP
  [[ "$preinstall_committed" == true ]] || /bin/rm -rf "$LOCK_DIR"
  exit "$exit_status"
}
trap preinstall_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

/bin/mkdir -p "$RECEIPT_DIR"
if ! /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "Capsomnia package installation refused: another install or uninstall is active." >&2
  exit 1
fi
print -r -- "$PPID" > "$LOCK_DIR/pid"

asset_kind() { /usr/bin/stat -f %HT "$1"; }
asset_metadata() { /usr/bin/stat -f '%u:%g:%Lp' "$1"; }
canonical_path() { print -r -- "${1:A}"; }
regular_asset() { [[ -f "$1" && ! -L "$1" && "$(asset_kind "$1")" == "Regular File" ]]; }
directory_asset() { [[ -d "$1" && ! -L "$1" && "$(asset_kind "$1")" == "Directory" ]]; }
file_hash() { /bin/cat "$1" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'; }
tree_hash() {
  /usr/bin/find "$1" -type l -print | /usr/bin/grep -q . && return 1
  local root="${1:A}" path relative kind metadata digest
  {
    while IFS= read -r path; do
      relative="${path#$root/}"
      [[ "$path" == "$root" ]] && relative=.
      kind="$(asset_kind "$path")"
      metadata="$(asset_metadata "$path")"
      digest=-
      [[ -f "$path" ]] && digest="$(file_hash "$path")"
      print -r -- "$relative	$kind	$metadata	$digest"
    done < <(/usr/bin/find -s "$root" -print)
  } | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}
package_receipt_contents() {
  local installed_user="$1" installed_uid="$2"
  print -r -- "format=Capsomnia-package-install-v1"
  print -r -- "user=$installed_user"
  print -r -- "uid=$installed_uid"
  print -r -- "app_path=$(canonical_path "$APP_PATH")"
  print -r -- "app_type=$(asset_kind "$APP_PATH")"
  print -r -- "app_metadata=$(asset_metadata "$APP_PATH")"
  print -r -- "app_tree_sha256=$(tree_hash "$APP_PATH")"
  print -r -- "launch_agent_path=$(canonical_path "$AGENT_PATH")"
  print -r -- "launch_agent_type=$(asset_kind "$AGENT_PATH")"
  print -r -- "launch_agent_metadata=$(asset_metadata "$AGENT_PATH")"
  print -r -- "launch_agent_sha256=$(file_hash "$AGENT_PATH")"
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
  directory_asset "$APP_PATH" && regular_asset "$AGENT_PATH" &&
    regular_asset "$HELPER_PATH" && regular_asset "$SUDOERS_PATH" &&
    regular_asset "$PACKAGE_RECEIPT" || return 1
  [[ "$(asset_metadata "$PACKAGE_RECEIPT")" == "0:0:644" ]] || return 1
  local stored installed_user installed_uid
  stored="$(/bin/cat "$PACKAGE_RECEIPT")"
  installed_user="$(print -r -- "$stored" | /usr/bin/awk -F= '$1 == "user" { print $2; exit }')"
  installed_uid="$(print -r -- "$stored" | /usr/bin/awk -F= '$1 == "uid" { print $2; exit }')"
  [[ -n "$installed_user" && "$installed_user" != *[!A-Za-z0-9._-]* ]] || return 1
  [[ -n "$installed_uid" && "$installed_uid" != *[!0-9]* ]] || return 1
  [[ "$stored" == "$(package_receipt_contents "$installed_user" "$installed_uid")" ]]
}

if [[ -e "$SOURCE_RECEIPT" || -L "$SOURCE_RECEIPT" ]]; then
  echo "Capsomnia package installation refused: a source-owned installation is present." >&2
  exit 1
fi

managed_target_exists=false
for target in "$APP_PATH" "$AGENT_PATH" "$HELPER_PATH" "$SUDOERS_PATH" "$PACKAGE_RECEIPT"; do
  if [[ -e "$target" || -L "$target" ]]; then managed_target_exists=true; break; fi
done
if [[ "$managed_target_exists" == true ]] && ! package_receipt_matches; then
  echo "Capsomnia package installation refused: existing managed paths are foreign or have drifted." >&2
  exit 1
fi

if [[ -e "$ROLLBACK_DIR" || -L "$ROLLBACK_DIR" ]]; then
  echo "Capsomnia package installation refused: unresolved package rollback evidence exists at $ROLLBACK_DIR." >&2
  exit 1
fi
/bin/mkdir -p "$RECEIPT_DIR"
/usr/bin/install -d -o root -g wheel -m 0700 "$ROLLBACK_DIR"
if [[ "$managed_target_exists" == true ]]; then
  /usr/bin/ditto "$APP_PATH" "$ROLLBACK_DIR/app"
  /usr/bin/ditto "$AGENT_PATH" "$ROLLBACK_DIR/launch-agent"
  /usr/bin/ditto "$HELPER_PATH" "$ROLLBACK_DIR/helper"
  /usr/bin/ditto "$SUDOERS_PATH" "$ROLLBACK_DIR/sudoers"
  /usr/bin/ditto "$PACKAGE_RECEIPT" "$ROLLBACK_DIR/package-install.receipt"
  /usr/bin/touch "$ROLLBACK_DIR/prior-package-present"
else
  /usr/bin/touch "$ROLLBACK_DIR/prior-package-absent"
fi
preinstall_committed=true
EOF
/bin/chmod 0755 "$SCRIPTS_DIR/preinstall"
/bin/cat > "$SCRIPTS_DIR/postinstall" <<'EOF'
#!/bin/zsh
set -euo pipefail

APP_NAME="Capsomnia"
LABEL="com.github.fuji-mak.capsomnia"
HELPER_PATH="/Library/PrivilegedHelperTools/capsomnia-pmset"
SUDOERS_PATH="/etc/sudoers.d/capsomnia"
SYSTEM_LAUNCH_AGENT="/Library/LaunchAgents/$LABEL.plist"
RECEIPT_DIR="/Library/Application Support/Capsomnia"
PACKAGE_RECEIPT_PATH="$RECEIPT_DIR/package-install.receipt"
LOCK_DIR="$RECEIPT_DIR/lifecycle.lock"
rollback_dir="$RECEIPT_DIR/package-upgrade-rollback"
early_cleanup_active=true
early_cleanup() {
  local exit_status=$? rollback_bad=false
  trap - EXIT INT TERM HUP
  if [[ "$early_cleanup_active" == true ]]; then
    if [[ -e "$rollback_dir/prior-package-present" ]]; then
      /bin/rm -rf "/Applications/$APP_NAME.app" "$SYSTEM_LAUNCH_AGENT" "$HELPER_PATH" "$SUDOERS_PATH" "$PACKAGE_RECEIPT_PATH" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/app" "/Applications/$APP_NAME.app" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/launch-agent" "$SYSTEM_LAUNCH_AGENT" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/helper" "$HELPER_PATH" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/sudoers" "$SUDOERS_PATH" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/package-install.receipt" "$PACKAGE_RECEIPT_PATH" || rollback_bad=true
      restored_package_matches || rollback_bad=true
    elif [[ -e "$rollback_dir/prior-package-absent" ]]; then
      /bin/rm -rf "/Applications/$APP_NAME.app" "$SYSTEM_LAUNCH_AGENT" "$HELPER_PATH" "$SUDOERS_PATH" "$PACKAGE_RECEIPT_PATH" || rollback_bad=true
      for path in "/Applications/$APP_NAME.app" "$SYSTEM_LAUNCH_AGENT" "$HELPER_PATH" "$SUDOERS_PATH" "$PACKAGE_RECEIPT_PATH"; do
        [[ ! -e "$path" && ! -L "$path" ]] || rollback_bad=true
      done
    else
      rollback_bad=true
    fi
    /usr/bin/pmset -a disablesleep 0 || rollback_bad=true
    if ! /usr/bin/pmset -g | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'; then
      rollback_bad=true
    fi
    if [[ "$rollback_bad" == true ]]; then
      echo "Package postinstall rollback could not be verified. Evidence preserved at: $rollback_dir" >&2
    fi
  fi
  if ! /bin/rm -rf "$LOCK_DIR"; then
    echo "Package postinstall could not release the lifecycle lock: $LOCK_DIR" >&2
  fi
  exit "$exit_status"
}
trap early_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

asset_kind() { /usr/bin/stat -f %HT "$1"; }
asset_metadata() { /usr/bin/stat -f '%u:%g:%Lp' "$1"; }
canonical_path() { print -r -- "${1:A}"; }
file_hash() { /bin/cat "$1" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'; }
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
package_receipt_contents() {
  print -r -- "format=Capsomnia-package-install-v1"
  print -r -- "user=$console_user"
  print -r -- "uid=$console_uid"
  print -r -- "app_path=$(canonical_path "/Applications/$APP_NAME.app")"
  print -r -- "app_type=$(asset_kind "/Applications/$APP_NAME.app")"
  print -r -- "app_metadata=$(asset_metadata "/Applications/$APP_NAME.app")"
  print -r -- "app_tree_sha256=$(tree_hash "/Applications/$APP_NAME.app")"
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
restored_package_matches() {
  [[ -d "/Applications/$APP_NAME.app" && ! -L "/Applications/$APP_NAME.app" ]] || return 1
  for path in "$SYSTEM_LAUNCH_AGENT" "$HELPER_PATH" "$SUDOERS_PATH" "$PACKAGE_RECEIPT_PATH"; do
    [[ -f "$path" && ! -L "$path" && "$(asset_kind "$path")" == "Regular File" ]] || return 1
  done
  [[ "$(/bin/cat "$PACKAGE_RECEIPT_PATH")" == "$(package_receipt_contents)" ]]
}

console_user="$(/usr/bin/stat -f "%Su" /dev/console 2>/dev/null || true)"
if [[ -z "$console_user" || "$console_user" == "root" || "$console_user" == "_mbsetupuser" ]]; then
  console_user="${SUDO_USER:-}"
fi

if [[ -z "$console_user" || "$console_user" == "root" || "$console_user" == *[!A-Za-z0-9._-]* ]]; then
  echo "Capsomnia installer could not determine the target user for sudoers." >&2
  exit 1
fi

console_uid="$(/usr/bin/id -u "$console_user")"

/bin/mkdir -p "$(dirname "$HELPER_PATH")" "$(dirname "$SUDOERS_PATH")"
/usr/sbin/chown root:wheel "$(dirname "$HELPER_PATH")" "$(dirname "$SUDOERS_PATH")"
/bin/chmod 0755 "$(dirname "$HELPER_PATH")" "$(dirname "$SUDOERS_PATH")"
/usr/sbin/chown root:wheel "$HELPER_PATH" "$SYSTEM_LAUNCH_AGENT"
/bin/chmod 0755 "$HELPER_PATH"
/bin/chmod 0644 "$SYSTEM_LAUNCH_AGENT"
/usr/sbin/chown -R root:wheel "/Applications/$APP_NAME.app"
/bin/chmod -R go-w "/Applications/$APP_NAME.app"

sudoers_tmp="$(/usr/bin/mktemp)"
rollback_dir="$RECEIPT_DIR/package-upgrade-rollback"
postinstall_committed=false
prior_package_present=false
if [[ -e "$rollback_dir/prior-package-present" ]]; then
  prior_package_present=true
elif [[ ! -e "$rollback_dir/prior-package-absent" ]]; then
  echo "Capsomnia package rollback state is missing or invalid." >&2
  exit 1
fi
sudoers_was_present="$prior_package_present"
receipt_was_present="$prior_package_present"
prior_loaded=false
prior_disabled=false
prior_running=false
if /bin/launchctl print "gui/$console_uid/$LABEL" >/dev/null 2>&1; then
  prior_loaded=true
else
  launch_status=$?
  [[ "$launch_status" -eq 113 ]] || exit "$launch_status"
fi
disabled_output="$(/bin/launchctl print-disabled "gui/$console_uid")"
if print -r -- "$disabled_output" | /usr/bin/grep -q "\"$LABEL\" => true"; then
  prior_disabled=true
fi
if /bin/launchctl asuser "$console_uid" /usr/bin/sudo -u "$console_user" /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  prior_running=true
else
  process_status=$?
  [[ "$process_status" -eq 1 ]] || exit "$process_status"
fi
cleanup() {
  local exit_status=$? rollback_bad=false loaded=false disabled=false running=false command_status output
  trap - EXIT INT TERM HUP
  if [[ "$postinstall_committed" != true ]]; then
    if [[ "$prior_package_present" == true ]]; then
      /bin/rm -rf "/Applications/$APP_NAME.app" "$SYSTEM_LAUNCH_AGENT" "$HELPER_PATH" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/app" "/Applications/$APP_NAME.app" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/launch-agent" "$SYSTEM_LAUNCH_AGENT" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/helper" "$HELPER_PATH" || rollback_bad=true
    else
      /bin/rm -rf "/Applications/$APP_NAME.app" "$SYSTEM_LAUNCH_AGENT" "$HELPER_PATH" || rollback_bad=true
    fi
    if [[ "$sudoers_was_present" == true ]]; then
      /bin/rm -rf "$SUDOERS_PATH" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/sudoers" "$SUDOERS_PATH" || rollback_bad=true
    else
      /bin/rm -rf "$SUDOERS_PATH" || rollback_bad=true
    fi
    if [[ "$receipt_was_present" == true ]]; then
      /bin/rm -rf "$PACKAGE_RECEIPT_PATH" || rollback_bad=true
      /usr/bin/ditto "$rollback_dir/package-install.receipt" "$PACKAGE_RECEIPT_PATH" || rollback_bad=true
    else
      /bin/rm -rf "$PACKAGE_RECEIPT_PATH" || rollback_bad=true
    fi
    if [[ "$prior_package_present" == true ]]; then
      restored_package_matches || rollback_bad=true
    fi
    /bin/launchctl bootout "gui/$console_uid" "$SYSTEM_LAUNCH_AGENT" 2>/dev/null || true
    if [[ "$prior_loaded" == true ]]; then
      /bin/launchctl bootstrap "gui/$console_uid" "$SYSTEM_LAUNCH_AGENT" || rollback_bad=true
    fi
    if [[ "$prior_disabled" == true ]]; then
      /bin/launchctl disable "gui/$console_uid/$LABEL" || rollback_bad=true
    else
      /bin/launchctl enable "gui/$console_uid/$LABEL" || rollback_bad=true
    fi
    if [[ "$prior_running" == true ]]; then
      /bin/launchctl asuser "$console_uid" /usr/bin/sudo -u "$console_user" /usr/bin/open "/Applications/$APP_NAME.app" || rollback_bad=true
    fi

    if /bin/launchctl print "gui/$console_uid/$LABEL" >/dev/null 2>&1; then
      loaded=true
    else
      command_status=$?
      [[ "$command_status" -eq 113 ]] || rollback_bad=true
    fi
    output="$(/bin/launchctl print-disabled "gui/$console_uid" 2>/dev/null)" || rollback_bad=true
    if print -r -- "$output" | /usr/bin/grep -q "\"$LABEL\" => true"; then disabled=true; fi
    if /bin/launchctl asuser "$console_uid" /usr/bin/sudo -u "$console_user" /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; then
      running=true
    else
      command_status=$?
      [[ "$command_status" -eq 1 ]] || rollback_bad=true
    fi
    [[ "$loaded" == "$prior_loaded" ]] || rollback_bad=true
    [[ "$disabled" == "$prior_disabled" ]] || rollback_bad=true
    [[ "$running" == "$prior_running" ]] || rollback_bad=true
  fi
  if [[ "$postinstall_committed" != true ]]; then
    /usr/bin/pmset -a disablesleep 0 || rollback_bad=true
    if ! /usr/bin/pmset -g | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+0'; then
      rollback_bad=true
    fi
  fi
  if ! /bin/rm -rf "$LOCK_DIR"; then
    rollback_bad=true
    [[ "$exit_status" -ne 0 ]] || exit_status=1
  fi
  /bin/rm -f "$sudoers_tmp"
  if [[ "$rollback_bad" == true ]]; then
    echo "Package postinstall rollback could not be verified. Evidence preserved at: $rollback_dir" >&2
  else
    /bin/rm -rf "$rollback_dir"
  fi
  exit "$exit_status"
}
trap cleanup EXIT
early_cleanup_active=false

cat > "$sudoers_tmp" <<SUDOERS
# Allow Capsomnia to toggle only its fixed pmset helper.
$console_user ALL=(root) NOPASSWD: $HELPER_PATH on, $HELPER_PATH off, $HELPER_PATH display-sleep
SUDOERS

/usr/sbin/visudo -cf "$sudoers_tmp"
/usr/bin/install -o root -g wheel -m 0440 "$sudoers_tmp" "$SUDOERS_PATH"

/bin/mkdir -p "$RECEIPT_DIR"
/usr/sbin/chown root:wheel "$RECEIPT_DIR"
/bin/chmod 0755 "$RECEIPT_DIR"

/bin/launchctl bootout "gui/$console_uid" "$SYSTEM_LAUNCH_AGENT" 2>/dev/null || true
/bin/launchctl asuser "$console_uid" /usr/bin/sudo -u "$console_user" /usr/bin/pkill -x "$APP_NAME" 2>/dev/null || true
/bin/sleep 1
/usr/bin/sudo -u "$console_user" /usr/bin/defaults write "$LABEL" ForceWelcomeOnNextLaunch -bool true
/bin/launchctl bootstrap "gui/$console_uid" "$SYSTEM_LAUNCH_AGENT"
/bin/launchctl enable "gui/$console_uid/$LABEL"
/bin/launchctl print "gui/$console_uid/$LABEL" >/dev/null

package_receipt_tmp="$(/usr/bin/mktemp)"
package_receipt_contents > "$package_receipt_tmp"
/usr/bin/install -o root -g wheel -m 0644 "$package_receipt_tmp" "$PACKAGE_RECEIPT_PATH"
/bin/rm -f "$package_receipt_tmp"
postinstall_committed=true
exit 0
EOF

/bin/chmod 0755 "$SCRIPTS_DIR/postinstall"

/usr/bin/xattr -cr "$PAYLOAD_ROOT" "$SCRIPTS_DIR"
/usr/bin/find "$PAYLOAD_ROOT" -name '._*' -type f -delete

/usr/bin/env COPYFILE_DISABLE=true /usr/bin/pkgbuild --analyze --root "$PAYLOAD_ROOT" "${PKGBUILD_FILTERS[@]}" "$COMPONENT_PLIST"
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$COMPONENT_PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :0:BundleIsRelocatable bool false" "$COMPONENT_PLIST"
/usr/libexec/PlistBuddy -c "Set :0:BundleOverwriteAction upgrade" "$COMPONENT_PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :0:BundleOverwriteAction string upgrade" "$COMPONENT_PLIST"

/usr/bin/env COPYFILE_DISABLE=true /usr/bin/pkgbuild \
  --root "$PAYLOAD_ROOT" \
  --scripts "$SCRIPTS_DIR" \
  --component-plist "$COMPONENT_PLIST" \
  "${PKGBUILD_FILTERS[@]}" \
  --identifier "$LABEL.pkg" \
  --version "$VERSION" \
  --install-location "/" \
  --min-os-version "13.5" \
  "$UNSIGNED_PKG"

EXPANDED_PKG="$WORK_DIR/expanded-pkg"
PAYLOAD_ARCHIVE="$WORK_DIR/payload.cpio.gz"
/usr/sbin/pkgutil --expand-full "$UNSIGNED_PKG" "$EXPANDED_PKG"
/usr/bin/xattr -cr "$EXPANDED_PKG/Payload" "$EXPANDED_PKG/Scripts"
/usr/bin/find "$EXPANDED_PKG/Payload" -name '._*' -type f -delete
/usr/bin/lsbom "$EXPANDED_PKG/Bom" \
  | /usr/bin/awk -F '\t' 'BEGIN { OFS = "\t" } $1 !~ /(^|\/)\._/ { $3 = "0/0"; print }' \
  > "$BOM_LIST"
/usr/bin/mkbom -i "$BOM_LIST" "$EXPANDED_PKG/Bom"

payload_file_count="$(/usr/bin/lsbom -s "$EXPANDED_PKG/Bom" | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
payload_install_kbytes="$(/usr/bin/du -sk "$EXPANDED_PKG/Payload" | /usr/bin/awk '{print $1}')"
/usr/bin/sed -E -i '' \
  "s/<payload numberOfFiles=\"[0-9]+\" installKBytes=\"[0-9]+\"\\/>/<payload numberOfFiles=\"$payload_file_count\" installKBytes=\"$payload_install_kbytes\"\\/>/" \
  "$EXPANDED_PKG/PackageInfo"

(
  cd "$EXPANDED_PKG/Payload"
  /usr/bin/find . | /usr/bin/cpio -o -H odc -z -R root:wheel > "$PAYLOAD_ARCHIVE"
) 2>/dev/null
/bin/rm -rf "$EXPANDED_PKG/Payload"
/bin/mv "$PAYLOAD_ARCHIVE" "$EXPANDED_PKG/Payload"
/usr/sbin/pkgutil --flatten "$EXPANDED_PKG" "$SANITIZED_UNSIGNED_PKG"
/bin/mv -f "$SANITIZED_UNSIGNED_PKG" "$UNSIGNED_PKG"

VERIFY_PKG="$WORK_DIR/verify-pkg"
/usr/sbin/pkgutil --expand-full "$UNSIGNED_PKG" "$VERIFY_PKG"
unexpected_owner="$(/usr/bin/lsbom "$VERIFY_PKG/Bom" | /usr/bin/awk -F '\t' '$3 != "0/0" { print; exit }')"
appledouble_entry="$(/usr/bin/lsbom -s "$VERIFY_PKG/Bom" | /usr/bin/awk '$0 ~ /(^|\/)\._/ { print; exit }')"
if [[ -n "$unexpected_owner" ]]; then
  echo "Package payload contains a non-root owner: $unexpected_owner" >&2
  exit 1
fi
if [[ -n "$appledouble_entry" ]]; then
  echo "Package BOM contains an AppleDouble entry: $appledouble_entry" >&2
  exit 1
fi

if [[ "$SKIP_SIGNING" == "true" ]]; then
  echo "$UNSIGNED_PKG"
else
  /usr/bin/productsign --sign "$PKG_SIGN_ID" "$UNSIGNED_PKG" "$SIGNED_PKG"
  echo "$SIGNED_PKG"
fi
