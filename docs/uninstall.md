# Remove LoopZ from macOS

LoopZ currently has no in-app uninstaller. These manual steps are for the
0.2.x installation using `com.lexasoft.loopz*` identities and the combined
`LoopZAudio.driver`; they deliberately remove saved mixes and preferences.
Back up `~/Library/Application Support/LoopZ` first if you want to keep them.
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
