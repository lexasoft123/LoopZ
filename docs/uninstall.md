# Remove LoopZ from macOS

LoopZ currently has no in-app uninstaller. These manual steps are for the
0.2.x installation using `com.lexasoft.loopz*` identities and the combined
`LoopZAudio.driver`; they deliberately remove saved mixes and preferences.
Back up `~/Library/Application Support/LoopZ` first if you want to keep them.
For removal that keeps saved mixes, use [Keep mixes during removal or downgrade](#keep-mixes-during-removal-or-downgrade)
instead of the destructive steps below.
For a separate `LoopZRoutingAudio.driver` installation or another signed-in
account using LoopZ, stop and arrange a removal plan for that installation.
That separate layout uses `/Library/Audio/Plug-Ins/HAL/LoopZRoutingAudio.driver`
instead of the combined driver below; do not blindly remove or replace that
independent slot. The legacy `com.lexasoft.loopz.bridge.plist` can remain from
older combined-driver installations, so the manual cleanup includes it.
The future `io.s-dev.loopz*` identity switch is still gated off; do not substitute
those names for a released 0.2.x installation.

1. In LoopZ Settings, turn **Start at login** off. Select non-LoopZ input/output
   devices in macOS Sound settings and close applications using LoopZ audio.
   Quit LoopZ, including any other signed-in account's LoopZ session.
2. In **System Settings → General → Login Items & Extensions**, turn LoopZ off
   under background activity. Do this while the app is still present so macOS
   can identify its registration. This also disables the approved setup helper;
   deleting the app alone does not reliably remove the BTM registration.
3. Run the following commands in Terminal as the account whose setup you are
   removing. `sudo` may request your administrator password. A `bootout` error
   saying the service was not found means it was already stopped; other errors
   need investigation before removing files. These commands stop only the
   named LoopZ jobs.

    ```sh
    launchctl bootout "gui/$(id -u)/com.lexasoft.loopz.session"
    sudo launchctl bootout system/com.lexasoft.loopz.routing
    sudo launchctl bootout system/com.lexasoft.loopz.bridge
    ```

4. While the apps are still present, clear this account's LoopZ preferences
   and permission decisions. A missing defaults domain or permission entry is
   expected after prior removal. Resetting permissions means a later
   installation must ask again. If `tccutil` cannot find a bundle, retain the
   error for support rather than editing the macOS privacy database manually.

    ```sh
    defaults delete com.lexasoft.loopz.editor
    defaults delete com.lexasoft.loopz.engine
    tccutil reset All com.lexasoft.loopz.engine
    tccutil reset All com.lexasoft.loopz.editor
    ```

5. Remove the fixed installed paths. The root support folder includes the
   Engine's new location, activation markers and installation recovery state;
   do not remove it during an unfinished maintenance transaction. The
   Applications Engine path covers older installations.

    ```sh
    sudo rm -f /Library/LaunchDaemons/com.lexasoft.loopz.routing.plist
    sudo rm -f /Library/LaunchDaemons/com.lexasoft.loopz.bridge.plist
    sudo rm -rf /Library/Audio/Plug-Ins/HAL/LoopZAudio.driver
    sudo rm -rf "/Library/Application Support/LoopZ"
    rm -rf "$HOME/Library/Application Support/LoopZ"
    sudo rm -rf /Applications/LoopZ.app
    sudo rm -rf "/Applications/LoopZ Engine.app"
    ```

6. Recheck that LoopZ is off in **Login Items & Extensions**. Finally restart
   Core Audio to unload the removed driver. **This briefly pauses sound in
   other applications**, so do it only when ready:

    ```sh
    sudo killall coreaudiod
    ```

## Reinstall after deleting the app

Put the complete signed release back at `/Applications/LoopZ.app`, then open
Settings and choose **Install audio components** or **Repair audio**. The app
[checks helper health and attempts one registration recovery](install.md#audio-setup-helper-recovery)
if an enabled background registration points to the deleted copy. If recovery
still cannot launch the helper, choose **Open audio approval settings**, turn
LoopZ off and on in **Login Items & Extensions**, then retry. Approval is not
necessarily accompanied by a password prompt.

An installation can leave driver activation pending even after the app was
quit or killed. **Finish audio setup** remains available on reopening; this
explicit action briefly pauses sound. Ordinary installation and update do not
restart Core Audio automatically.

## Keep mixes during removal or downgrade

Use this procedure for either `com.lexasoft.loopz*` or `io.s-dev.loopz*`
components, including a machine that started the identity update. It keeps
this account's mixes and preferences. A committed identity update has no
in-place downgrade: remove the audio components, then install the complete
signed older app. The retained device UIDs keep mixes readable by 0.2.3.

1. If LoopZ reports an interrupted update, run **Recover** first. Do not delete
   `/Library/Application Support/LoopZ` while `identity-migration/context.plist`,
   `identity-migration/maintenance.plist`, `identity-machine-cleanup/maintenance.plist`
   `maintenance-session.plist`, `engine-location-broker-recovery/manifest.plist`
   or `maintenance.plist` exists there, or while an account has a journal under
   `identity-account-data/`. Recover an account's journal from that account.
   Those journals and their
   `.maintenance-*` directories contain the originals needed for rollback.
   If recovery refuses an untrusted component, keep the folder and its
   diagnostics for support before removing anything. Complete any pending
   legacy audio reload when ready; that action briefly pauses other audio.
2. Back up this account's entire `~/Library/Application Support/LoopZ` folder.
   Keep `routes.json`, `routes.json.backup`, audio-settings sidecars and every
   `*.identity-edit-*` file. Also keep `~/Library/Preferences`, the LoopZ
   WebKit data and caches until their user state has been carried over. Never
   delete another account's files. Dormant accounts may retain inert legacy
   files until they open LoopZ and finish their own update.
3. Turn **Start at login** off, then disable LoopZ background items in
   **System Settings → General → Login Items & Extensions** while the app is
   still installed. Select physical input/output devices in Sound settings,
   quit apps using LoopZ audio, and quit LoopZ in every signed-in account.
4. Stop these specific jobs as the account being removed. A service-not-found
   error means it was already stopped; investigate other errors before deleting
   files. The developer/test jobs are included only if present.

    ```sh
    launchctl bootout "gui/$(id -u)/com.lexasoft.loopz.session"
    launchctl bootout "gui/$(id -u)/io.s-dev.loopz.session"
    launchctl bootout "gui/$(id -u)/com.lexasoft.loopz.engine"
    launchctl bootout "gui/$(id -u)/com.lexasoft.loopz.testsource"
    sudo launchctl bootout system/com.lexasoft.loopz.routing
    sudo launchctl bootout system/com.lexasoft.loopz.bridge
    sudo launchctl bootout system/com.lexasoft.loopz.setup
    sudo launchctl bootout system/io.s-dev.loopz.routing
    sudo launchctl bootout system/io.s-dev.loopz.setup
    ```

5. After recovery has finished and the jobs are stopped, remove the fixed
   shared components below. Preserve the entire account support directory;
   its `Session/engine.plist` can be moved into the backup so the next installed
   version recreates its own job. Do not use this combined-driver procedure for
   the separate `LoopZRoutingAudio.driver` layout.

    ```sh
    sudo rm -f /Library/LaunchDaemons/com.lexasoft.loopz.routing.plist
    sudo rm -f /Library/LaunchDaemons/com.lexasoft.loopz.bridge.plist
    sudo rm -f /Library/LaunchDaemons/io.s-dev.loopz.routing.plist
    sudo rm -rf /Library/Audio/Plug-Ins/HAL/LoopZAudio.driver
    sudo rm -rf "/Library/Application Support/LoopZ"
    sudo rm -rf "/Applications/LoopZ Engine.app"
    sudo rm -rf /Applications/LoopZ.app
    ```

6. Recheck that LoopZ background items are disabled. When ready, restart Core
   Audio with `sudo killall coreaudiod`. This briefly pauses sound in other
   applications; run it only when ready. Then install the desired complete
   signed app and repair audio. Saved mixes remain in this account's support directory.
   This procedure leaves macOS privacy entries alone; no TCC reset is needed.

## Existing developer removal script

From a source checkout, `python3 scripts/uninstall_loopz.py --preflight` is a
read-only review by default; it is not an in-app uninstall feature and not a
requirement for end users. It inspects fixed component ownership, pending
recovery, audio defaults and discoverable GUI sessions. It can refuse removal
when LoopZ or login startup is active, another account cannot be inspected, or
an update/removal journal needs recovery. Inspect its report and resolve the
stated condition; do not treat a refused preflight as permission to delete
recovery state. Its separate `--remove --expect-plan-sha SHA256` mode requires
administrator context and a fresh reviewed plan, and uses guarded recovery;
the manual commands above do not offer that transactional rollback.
