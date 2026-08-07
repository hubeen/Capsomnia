# Intel macOS 13.5 Validation

This fork supports source installation on Intel Macs running macOS 13.5 or later with Xcode 15 and Swift 5.9.

## Automated checks

Run from the repository root:

```sh
swift --version
xcodebuild -version
swift build -c release
swift test
./scripts/test-install-lifecycle.sh
SKIP_SIGNING=true ./scripts/build-pkg.sh "$TMPDIR/capsomnia-pkg"
```

Both release executables must be x86_64 and declare a 13.5 deployment target:

```sh
file .build/release/Capsomnia .build/release/capsomnia-pmset
otool -l .build/release/Capsomnia | grep -A3 LC_BUILD_VERSION
otool -l .build/release/capsomnia-pmset | grep -A3 LC_BUILD_VERSION
```

## Source-install ownership

The source installer owns only `~/Applications/Capsomnia.app`, the user LaunchAgent, and shared privileged files proven by its root-owned receipt. It refuses to overwrite package-owned, foreign, symlinked, or otherwise unproven state. The package installation under `/Applications` and its system LaunchAgent remain package-owned.

Installation uses a root-owned transaction journal. A failure before commit restores the recorded pre-state and normal sleep. If rollback or sleep-state verification cannot be proven, the command exits nonzero and retains the journal as recovery evidence.
Install and uninstall operations share a root-owned lifecycle lock. Uninstall snapshots every managed asset and restores the complete pre-state if any deletion fails, leaving recovery evidence when rollback cannot be verified.

Package installs write `/Library/Application Support/Capsomnia/package-install.receipt`, which binds the package app, system LaunchAgent, helper, and sudoers rule. Package preinstall refuses a source receipt and refuses any existing managed target unless every target still matches that package receipt. Before payload replacement, preinstall snapshots every package-owned asset. If activation fails, postinstall restores the complete prior payload, sudoers rule, receipt, and console-user runtime state; unverifiable rollback retains the snapshot as recovery evidence. The new receipt is committed only after LaunchAgent verification. Neither package install nor uninstall removes unreceipted legacy paths. The bundled uninstaller applies the same collision, symlink, foreign-file, and provenance-drift checks.

## Manual Intel hardware checklist

1. Confirm `uname -m` is `x86_64` and macOS is 13.5 or later.
2. Run `./scripts/install.sh` and supply administrator credentials.
3. Confirm the app starts from `~/Applications/Capsomnia.app` and its LaunchAgent is loaded and running.
4. Turn Caps Lock on and verify the menu-bar active indicator and `pmset -g` `SleepDisabled 1` agree.
5. Turn Caps Lock off and verify `SleepDisabled 0`.
6. Run `swift test` to cover shortcut handling, all-caps prevention, Accessibility failure behavior, and settings persistence regressions.
7. With safe power and ventilation, verify closed-lid behavior with and without an external display.
8. Quit or uninstall the app and verify normal sleep is restored.
9. Run the lifecycle harness to verify same-owner reinstall/update, settings preservation, and ownership validation.
10. Run the bundled source uninstaller and verify `SleepDisabled 0`; confirm package-owned paths are untouched.

Do not mark a release compatible until every automated check and applicable hardware item passes on an Intel Mac.
## Recovery evidence

Source installations use receipt format v3 at `/Library/Application Support/Capsomnia/source-install.receipt`. The receipt binds each managed path, its ownership and mode, the full app-tree hash, and the transaction identifier. Transaction journals are stored under `/Library/Application Support/Capsomnia/transactions/<transaction-id>`.

A successful rollback removes its journal. An unsafe terminal state leaves the journal in place with a `rollback-unverified` marker and exits nonzero. Do not delete that evidence until the machine state has been inspected and restored. To force normal sleep during manual recovery, run:

```sh
sudo pmset -a disablesleep 0
pmset -g | grep SleepDisabled
```

Confirm the second command reports `SleepDisabled 0`, inspect the retained snapshots and state markers, and restore the affected paths from the journal before removing it. Unsafe uninstall rollback prints its recovery ID, retained journal path, and deterministic recovery procedure. The source uninstaller removes shared assets only when the v3 receipt still proves ownership; provenance drift requires manual inspection rather than destructive cleanup.

Source builds are unsigned. macOS may require an explicit local trust decision, and this fork does not claim upstream signing or notarization.