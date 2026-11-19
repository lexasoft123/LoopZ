# Dual identity recognition (rename phase 2)

Status: implemented in P2; shipped values are **not** flipped (P4 flips them, P3 migrates installed
components). This records what the code accepts so the flip and updates from old installs are safe.

P3's gated transaction, update order, interruption recovery and pending-state
contract are described in [identity-migration.md](identity-migration.md).

## Identity sets

`identity/loopz-identities.json` holds, besides the shared team id and requirement templates:

| Block | Meaning |
|---|---|
| `current` | The values this build ships (still `com.lexasoft.loopz*`). Selected by default. |
| `target` | `io.s-dev.loopz*`, derived mechanically from `current` (`com.lexasoft.loopz` → `io.s-dev.loopz`; the editor application and its defaults domain are exactly `io.s-dev.loopz`). Same Team ID `USJ7H3X44X`. Exception: the four Core Audio UID values follow `target_core_audio_uid_generation` (below). |
| `legacy` | Frozen record of the shipped `com.lexasoft.loopz*` values. Never edited; pinned by `identity/legacy.golden.json`, which also freezes `legacy_map` and every identity outside the old namespace (`invariant`). |
| `legacy_map` | Names the `legacy` key of every `current`/`target` identity. |
| `declared_current_differences` | Identities whose `current` value may differ from `legacy` (empty). |

`python3 scripts/generate_identities.py --check` fails on key collisions, a missing or non-mechanical
`target`, targets that collide, `legacy` drifting from the golden file, an undeclared
`current != legacy`, and stale generated files. `tests/identity_tests.py` pins key legacy and target
values as literals and runs with either UID generation. `scripts/check_configured_plists.py` fails if a configured plist keeps
`@LOOPZ_ID_` or an empty `<string>` (except the driver's deliberately empty `CFBundleIconFile`).

`-DLOOPZ_IDENTITY_SET=target` (default `current`) makes the unprefixed bindings (`LOOPZ_ID_*`,
`loopz_identities.X`, `LOOPZ_ID_*` CMake variables, configured plists) use the target set. It exists
only to prove the flip: `cmake --preset target-identities`, build, `ctest --preset target-identities`
runs the same tests with target values (Python tests inherit `LOOPZ_IDENTITY_SET=target`).
`LOOPZ_ID_CURRENT_*`, `LOOPZ_ID_TARGET_*` and `LOOPZ_ID_LEGACY_*` stay available explicitly.

## Core Audio UIDs: one generation switch

Device UIDs and the model UID are persistent data keys (other apps, aggregate devices, saved
mixes and macOS defaults store them), not code identities. Owner decision (recorded 2026-11-20):
**keep** the legacy values. The key `target_core_audio_uid_generation` in
`identity/loopz-identities.json` (`legacy` | `target`, committed value `legacy`) is the only switch.
It alone decides the four target Core Audio values (they are not listed in the JSON: the generator derives them from the key, so flipping only the key is sufficient) `device_uid_prefix`, `model_uid`, `legacy_device_uid`
and `legacy_model_uid`:

| Key | Those four `target` values | `current` set | P3 `identityMappedSettings` for LoopZ device UIDs |
|---|---|---|---|
| `legacy` | equal the legacy/current values (`com.lexasoft.loopz.device.`, `...device.model.v2`, `...audio.feasibility.v1`, `...audio.model.v1`) | unchanged | no-op: saved mixes and defaults keep their device references |
| `target` | derived mechanically (`io.s-dev.loopz.device.` ...) | unchanged | maps `com...` to `io...` as in P3 |

`generate_identities.py` rejects a missing or unknown key value and still requires every other target identity to be mechanical.
`LOOPZ_ID_TARGET_UID_GENERATION` / `loopz_identities.TARGET_UID_GENERATION` expose the key.
Recognition does not depend on the switch: `LOOPZ_ID_MECHANICAL_TARGET_CORE_AUDIO_*` /
`loopz_identities.MECHANICAL_TARGET` are always the `io.s-dev.loopz` spelling, so a `com` or `io` UID
is recognised in every build and flipping the key later needs no recognition change. Flipping it
would be its own user-visible migration (apps lose their selected device).

Every driver, Engine, interface and tooling string that carries these values is generated from the
same source:

| String | Used by |
|---|---|
| `CORE_AUDIO_DEVICE_UID_PREFIX` | Engine device UID `prefix + id` (`transport_pool.cpp`, `transport_message.mm`, `public_timing.mm`); editor catalogs and maintenance (`audio_maintenance.mm`, `identity_maintenance.hpp`); the P3 mapper (`identity_migration.hpp`, `TARGET` side); recognition; developer scripts (`check_*.py`, `install_routing.py`) |
| `CORE_AUDIO_MODEL_UID` | routing driver model UID property (`driver/routing/properties.cpp`) |
| `CORE_AUDIO_LEGACY_DEVICE_UID`, `CORE_AUDIO_LEGACY_MODEL_UID` | original single-device driver (`driver/LoopZAudio.c`, `driver_protocol.hpp`) and install check (`install/check.mm`) |
| `LOOPZ_ID_LEGACY_DEVICE_PREFIX`, `..._AUDIO_FEASIBILITY_V1`, `..._DEVICE_MODEL_V2` | frozen legacy record: mapper source side, recognition |
| `LOOPZ_ID_MECHANICAL_TARGET_CORE_AUDIO_*` | recognition only (`identity_recognition.hpp`, `loopz_recognition.py`) |
| `LoopZAudioBox_UID` | namespace-free box UID; not affected |

The interface has no UID prefix literal; it receives UIDs from the Engine.

## What recognition accepts

**Accepted identities are always both generations** - the frozen `legacy` record and the `target` -
in every build, whichever set `LOOPZ_IDENTITY_SET` selects. The selected (active) set decides only
what is **written or signed**; `canonical*` helpers map either generation to it. A current build
therefore already recognises `io.s-dev.loopz*` UIDs, bundle ids and peers, and a target build still
recognises `com.lexasoft.loopz*`.

Helpers (one place each): `native/platform/macos/include/loopz/macos/identity_recognition.hpp`
(namespace `loopz::macos::recognition`, alias `loopz_identity`) and `scripts/loopz_recognition.py`:

- `isLoopZDeviceUid` / `hasLoopZDevicePrefix` / `isSingleDeviceUid` / `canonicalDeviceUid` /
  `sameDeviceUid` / `isLoopZModelUid` (routing model only), `isLoopZBundleId` (the bare root counts),
  `isEngineBundleId`, `componentKind`, `launchdLabels` / `launchdPlistNames` / `machServiceNames`
  (active first, then the other generations), `pinClause`.
- `tests/identity_tests.py` and `identity_recognition_tests.cpp` use literals of both generations
  and run in both builds, so rejecting either generation in either build fails them.

## Code-signing pins

Generated clauses (`LOOPZ_ID_PIN_*`, `loopz_identities.pin`, runtime `pinClause`/`pin_clause`) are
`(identifier "<active>" or identifier "<other generation(s)>")` inside the existing team-OU and
Developer ID marker clauses, in every build.

* **Peer pins accept both generations**: editor<->Engine (`editor/client.mm`), helper pins editor,
  editor pins setup helper, routing driver bundle pin, broker/driver `brokerRequirement`, broker
  `--engine-requirement`, `session_host` Engine requirement, setup/uninstall/update scripts that write
  those pins, running-process checks (`active_session`), `check_background_routing`.
* **Exact (active-only)**: `codesign --identifier`, signing, notarization and verification of freshly
  built output, and the `cdhash` pins of the local installers. Installed-component verification by
  identifier equality (`verify_code`) is P3 migration work.

**Installed policies.** Fresh output (packages, staged pins, daemon definitions) always carries the
dual pin. An *installed* routing trust policy is also accepted if it is exactly the P1/pre-P2
com-only form: the frozen strings `p1_installed_policies` in `identity/loopz-identities.json`
(pinned by the golden file; generated as `LOOPZ_ID_P1_*` / `loopz_identities.P1_*`). This applies at
`driver_update.verify_driver(installed=True)`, `uninstall_host.installed_pin_valid`,
`BrokerPolicy.installed_plists()` / `installed_argvs()` (production defaults only; used for both the installed definition and the LOADED launchd job arguments) and
`routingDaemonDefinitionValid` (installation_setup). Any other pin is still rejected.

## Which generations can meet in the field

Builds from P2 on (either set) trust peers of both generations. Components shipped **before** P2 pin
only `com.lexasoft.loopz*` and cannot be changed.

| Pair | Works? |
|---|---|
| P2+ editor (any set) + P2+ Engine / helper / broker / driver (any generation) | Yes: every peer pin accepts both generations. |
| P2+ editor + pre-P2 Engine, helper, broker or driver (`com`) | The P2+ side accepts `com`. A pre-P2 helper/broker/driver pins only the `com` editor/Engine, so it rejects a target-signed (`io`) editor/Engine until P3 replaces it (helper first, then broker plist and driver pin). |
| pre-P2 editor (`com`) + target components (`io`) | Does not work: the old editor pins only `com.lexasoft.loopz.engine`/`setup`. Replace editor and Engine together; never leave an old editor talking to `io` components. |
| new driver + old Engine, or old driver + new Engine | Device transport accepts either UID generation (`transport_message`); timing observation (`public_timing`) addresses the active UID only and falls back to the published default until both are replaced. |

P3 owns update ordering, SMAppService/launchd unregistration and old-job removal; P4 flips values.

## Saved state

Routes store device ids (the UID is derived), so `routes.json` needs no rewrite. Anything that stores
or reads a UID (audio settings, defaults, catalogs, probes, install guards) goes through the helpers,
so `com.lexasoft.loopz.device.X` and `io.s-dev.loopz.device.X` name the same device and the active
prefix is what gets written.
