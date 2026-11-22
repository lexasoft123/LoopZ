import test from "node:test";
import assert from "node:assert/strict";
import { build } from "esbuild";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import copy from "../src/locales/copy.json" with { type: "json" };
// The markup of one consent row (matched by data-kind) in rendered output.
const html_row = (html, kind) => {
    const start = html.indexOf(`data-kind="${kind}"`);
    assert(start >= 0, kind);
    return html.slice(start, html.indexOf("</li>", start));
};
import {
    cancelAvailable,
    labelText,
    loginUnknown,
    blocksMaintenance,
    consentRows,
    loginRowState,
    resumesRecovery,
    migrationView,
    unreachableCodes,
} from "../src/migration.js";

// Decision record section 11, written out independently of the implementation.
// Each entry is the exact English string (one full sentence per kind, because
// Russian and Chinese cannot interpolate "{the microphone / app audio}").
const section11 = [
    "Finish updating LoopZ. Your audio keeps playing with the previous version until you do.",
    "LoopZ has a new app identity. Updating replaces its background audio components.",
    "macOS will ask again for microphone and app audio access. Your earlier choices cannot be carried over.",
    "macOS may ask you to allow LoopZ in Login Items.",
    "Start LoopZ at login.",
    "We could not read your previous setting.",
    "Select your LoopZ devices again in apps such as Zoom or OBS after the update.",
    "Other accounts on this Mac need to open LoopZ once to finish the update. LoopZ will not start at login for them until then.",
    "Sign out of {names} or quit LoopZ there, then try again.",
    "Allow LoopZ Engine to use the microphone to continue.",
    "Allow LoopZ Engine to use app audio to continue.",
    "If you skip, microphone sources stay silent until you allow LoopZ Engine in Privacy settings.",
    "If you skip, app audio sources stay silent until you allow LoopZ Engine in Privacy settings.",
    "Reload audio to finish. Sound from all apps pauses briefly.",
    "Allow LoopZ in Login Items to start it at login.",
    "macOS could not add LoopZ to Login Items. You can turn it on later in Settings.",
    "Finish the update for this account.",
    "An update was interrupted. Recover to continue.",
    "The update did not finish. LoopZ restored the previous version. Nothing was lost.",
    "LoopZ Engine was not allowed to use the microphone, so LoopZ restored the previous version.",
    "LoopZ Engine was not allowed to use app audio, so LoopZ restored the previous version.",
    "The previous LoopZ Engine is missing, so there is no earlier version to return to. Your mixes are kept.",
    "The previous audio components changed. Reinstall LoopZ before finishing setup.",
    "An earlier update is unfinished and could not be recovered here.",
    "LoopZ could not verify the installed audio components. Remove them and install again.",
    "An old LoopZ background item is still registered. LoopZ will retry.",
    "Some settings could not be restored. Open LoopZ again to retry.",
    "LoopZ kept a copy of a mix you changed during the update: {path}.",
    "LoopZ is up to date.",
    // Buttons the brief names.
    "Open Login Items",
    "Keep it off",
    "Reload audio",
    "Allow",
    "Skip for now",
    "Not allowed",
    "Couldn't verify",
    "Show logs",
];
// Strings this package adds beyond the table (headings, buttons, step labels).
const extras = [
    "Finish updating LoopZ",
    "Microphone",
    "App audio",
    "Allowed",
    "Not asked yet",
    "Allow the setup helper",
    "Prepare this account",
    "Set up start at login",
    "Check access",
    "Replace audio components",
    "Remove old items",
    "Restore previous version",
    "Not started",
    "In progress",
    "Waiting for you",
    "Blocked",
    "Needs approval",
    "Skipped",
    "Needs attention",
    "Update steps",
    "another account",
    "Allow microphone",
    "Try microphone again",
    "Skip microphone for now",
    "Open microphone privacy settings",
    "Allow app audio",
    "Try app audio again",
    "Skip app audio for now",
    "Open app audio privacy settings",
    "{names} and another account",
    "LoopZ could not find the record of the interrupted update. Quit LoopZ and open it again to continue.",
    "Continue",
    "Update LoopZ",
    "Recover",
    "Try again",
    "Check again",
    "Check microphone again",
    "Check app audio again",
    "macOS has this blocked for LoopZ Engine. Allow it in System Settings → Privacy & Security → Microphone, or skip for now.",
    "macOS has this blocked for LoopZ Engine. Allow it in System Settings → Privacy & Security → System Audio Recording, or skip for now.",
    "Allow the LoopZ setup helper in System Settings, then continue.",
    "LoopZ could not finish the update. Show logs for details.",
    "An unreadable update record was set aside. You can start the update again.",
    "The update was applied, but LoopZ has not confirmed it yet. Continue to check again.",
];

const temporary = await mkdtemp(join(tmpdir(), "loopz-migration-"));
try {
    const output = join(temporary, "render.mjs");
    await build({
        stdin: {
            contents: `import React from 'react'; import {renderToStaticMarkup} from 'react-dom/server';
import {MigrationPanel, MigrationBanners} from './src/Migration.jsx';
import {AudioSetup} from './src/AudioSetup.jsx';
import {setLanguage} from './src/i18n.js';
export function render(state, language = 'en') {
    setLanguage(language);
    const calls = [];
    const transport = request => { calls.push(request); return Promise.resolve({ok: true}); };
    const html = renderToStaticMarkup(React.createElement(React.Fragment, null,
        React.createElement(MigrationPanel, {state, transport, refresh() {}, onShowLogs() {}}),
        React.createElement(MigrationBanners, {state, transport, refresh() {}, onShowLogs() {}})));
    return {html, calls};
}
export function renderSetup(state) {
    setLanguage('en');
    return renderToStaticMarkup(React.createElement(AudioSetup, {state}));
}`,
            resolveDir: new URL("..", import.meta.url).pathname,
            loader: "jsx",
        },
        bundle: true,
        platform: "node",
        format: "esm",
        outfile: output,
        banner: {
            js: "import {createRequire} from 'node:module'; const require = createRequire(import.meta.url);",
        },
    });
    const { render, renderSetup } = await import(pathToFileURL(output));

    const steps = (status = "pending") =>
        [
            "setup-helper",
            "pending-account",
            "target-login",
            "consent",
            "helper-migration",
            "retire-legacy",
            "rollback",
        ].map((id) => ({ id, status }));
    const snapshot = (code, extra = {}, result) => ({
        version: 1,
        state: code,
        busy: false,
        loginChoice: "on",
        legacyLoginKnown: false,
        requiredConsent: [],
        consent: {},
        consentWaived: {},
        steps: steps(),
        ...(result ? { result } : {}),
        ...extra,
    });
    const state = (migration, probe) => ({
        connected: false,
        installation: {
            checked: true,
            maintenanceAvailable: true,
            components: Object.fromEntries(
                ["engine", "driver", "service"].map((key) => [
                    key,
                    { state: "installed", detail: "" },
                ]),
            ),
            ...(probe ? { identityMigrationState: probe } : {}),
        },
        background: {},
        identityMigration: migration,
    });
    const screen = (migration, probe) =>
        migrationView(state(migration, probe))?.id ?? null;

    test("every section 11 string has copy in en, ru and zh, and none is orphaned", async () => {
        for (const key of [...section11, ...extras]) {
            const entry = copy[key];
            assert(entry, `missing copy: ${key}`);
            assert.equal(entry.length, 2, key);
            for (const [index, name] of ["ru", "zh"].entries()) {
                assert(
                    typeof entry[index] === "string" && entry[index].trim(),
                    `${name} translation: ${key}`,
                );
                assert.notEqual(
                    entry[index],
                    key,
                    `${name} untranslated: ${key}`,
                );
                for (const variable of key.match(/\{\w+\}/g) ?? [])
                    assert(
                        entry[index].includes(variable),
                        `${name} keeps ${variable}: ${key}`,
                    );
            }
        }
        // Each key is referenced by the interface (no orphan keys).
        const files = (
            await readdir(new URL("../src", import.meta.url))
        ).filter((name) => /\.(jsx?)$/.test(name));
        let source = "";
        for (const file of files)
            source += await readFile(
                new URL(`../src/${file}`, import.meta.url),
                "utf8",
            );
        for (const key of [...section11, ...extras]) {
            if (key === "Show logs") continue;
            assert(
                source.includes(JSON.stringify(key).slice(1, -1)),
                `orphan key: ${key}`,
            );
        }
    });
    test("the two removed codes have no user copy and no UI mapping", async () => {
        assert.deepEqual(unreachableCodes, [
            "btm-migration-preflight-required",
            "repair-payload-unavailable",
        ]);
        const files = (
            await readdir(new URL("../src", import.meta.url))
        ).filter(
            (name) => /\.(jsx?|json)$/.test(name) || name.endsWith(".json"),
        );
        for (const file of [...files, "locales/copy.json"]) {
            if (file === "locales") continue;
            let text;
            try {
                text = await readFile(
                    new URL(`../src/${file}`, import.meta.url),
                    "utf8",
                );
            } catch {
                continue;
            }
            for (const code of unreachableCodes)
                if (file !== "migration.js")
                    assert(!text.includes(code), `${file} mentions ${code}`);
        }
        // In every gate-on state they render the generic failure, never their name
        // and never a Repair or Update action.
        for (const code of unreachableCodes) {
            const { html } = render(
                state(snapshot(code, {}, { ok: false, code })),
            );
            assert(!html.includes(code));
            assert(
                html.includes(
                    "LoopZ could not finish the update. Show logs for details.",
                ),
            );
            assert(!/Repair|Update audio components/.test(html));
        }
    });
    test("gate-off leaves the interface alone", () => {
        assert.equal(migrationView(state(null)), null);
        assert.equal(
            migrationView(state(null, "consent-reprompt-expected")),
            null,
        );
        assert.equal(
            blocksMaintenance(state(null, "identity-migration-required")),
            false,
        );
        const { html } = render(state(null, "identity-migration-required"));
        assert.equal(html, "");
        // Existing audio maintenance is untouched.
        assert(renderSetup(state(null)).includes("Repair audio"));
    });
    test("which screen shows is decided by state, discriminating overloaded codes", () => {
        assert.equal(
            screen(snapshot("idle"), "identity-migration-required"),
            "sheet",
        );
        // WP4b still reports the legacy install as consent-reprompt-expected.
        assert.equal(
            screen(snapshot("idle"), "consent-reprompt-expected"),
            "sheet",
        );
        assert.equal(
            screen(snapshot("idle"), "account-finish-required"),
            "sheet",
        );
        assert.equal(
            screen(snapshot("idle"), "identity-recovery-required"),
            "recovery",
        );
        assert.equal(screen(snapshot("idle")), null);
        assert.equal(screen(snapshot("idle", { launchRetrying: true })), null);
        assert.equal(
            screen(
                snapshot("idle", { launchRetrying: true }),
                "identity-migration-required",
            ),
            "busy",
        );
        assert.equal(
            blocksMaintenance(
                state(snapshot("idle", { launchRetrying: true })),
            ),
            false,
        );
        assert(
            !renderSetup(
                state(snapshot("idle", { launchRetrying: true })),
            ).includes("disabled"),
        );
        assert.equal(screen(snapshot("awaiting-choices")), "sheet-prepared");
        assert.equal(screen(snapshot("migrating")), "busy");
        assert.equal(
            screen(
                snapshot("complete", {}, { ok: true, identityMigrated: true }),
            ),
            "success",
        );
        const code = "consent-reprompt-expected";
        assert.equal(
            screen(snapshot(code, {}, { ok: true, identityMigrated: true })),
            "failed",
        );
        assert.equal(
            screen(snapshot(code, {}, { ok: false, rollbackCompleted: true })),
            "consent-rolled-back",
        );
        assert.equal(
            screen(
                snapshot(
                    code,
                    {},
                    {
                        ok: false,
                        consentWaiverRequired: true,
                        requiredConsentWaivers: ["microphone"],
                    },
                ),
            ),
            "sheet-prepared",
        );
        assert.equal(
            screen(
                snapshot(
                    code,
                    {},
                    { ok: false, preMigrationConsentRequired: true },
                ),
            ),
            "sheet-prepared",
        );
        assert.equal(
            screen(
                snapshot(
                    code,
                    {},
                    {
                        ok: false,
                        activationRequired: true,
                        rollbackCompleted: true,
                    },
                ),
            ),
            "activation-required",
        );
        assert.equal(screen(snapshot(code, {}, { ok: false })), "failed");
        assert.equal(
            screen(
                snapshot(
                    "other-account-active",
                    {},
                    { otherAccountsLegacyActive: ["ana"] },
                ),
            ),
            "other-account-active",
        );
        assert.equal(
            screen(
                snapshot(
                    "login-item-approval-required",
                    {},
                    { accountCommitted: true },
                ),
            ),
            "login-approval",
        );
        assert.equal(
            screen(snapshot("login-item-unavailable")),
            "login-unavailable",
        );
        assert.equal(
            screen(snapshot("account-finish-required")),
            "account-finish",
        );
        assert.equal(screen(snapshot("recovery-required")), "recovery");
        assert.equal(
            screen(snapshot("identity-recovered", {}, { ok: false })),
            "recovered",
        );
        assert.equal(
            screen(
                snapshot(
                    "identity-recovered",
                    {},
                    { activationRequired: true },
                ),
            ),
            "activation-required",
        );
        assert.equal(
            screen(
                snapshot(
                    "activation-required",
                    {},
                    { activationRequired: true },
                ),
            ),
            "activation-required",
        );
        assert.equal(
            screen(snapshot("committed-pending-proof")),
            "committed-pending-proof",
        );
        assert.equal(
            screen(
                snapshot(
                    "retirement-pending",
                    {},
                    { ok: true, code: "legacy-helper-retirement-pending" },
                ),
            ),
            "retirement-pending",
        );
        for (const code of [
            "legacy-reload-state-changed",
            "engine-location-recovery-required",
            "legacy-component-untrusted",
            "account-settings-conflict",
            "account-rollback-pending",
        ])
            assert.equal(screen(snapshot(code)), "final-notice", code);
        assert.equal(screen(snapshot("something-new")), "failed");
        assert.equal(screen(snapshot("approval-required")), "sheet");
    });
    test("unverified, timed out and denied are different outcomes", () => {
        const rows = (status) =>
            consentRows(
                snapshot("awaiting-choices", {
                    requiredConsent: ["microphone"],
                    consent: { microphone: status },
                }),
                {},
            );
        assert.equal(rows("unverified")[0].group, "unverified");
        assert.equal(rows("timed-out")[0].group, "unverified");
        assert.equal(rows("denied")[0].group, "denied");
        assert.equal(rows("restricted")[0].group, "denied");
        assert.equal(rows("authorized")[0].group, "allowed");
        assert.equal(rows(undefined)[0].group, "pending");
        const page = (status) =>
            render(
                state(
                    snapshot("awaiting-choices", {
                        requiredConsent: ["microphone"],
                        consent: { microphone: status },
                    }),
                ),
            ).html;
        const unverified = page("unverified");
        assert(unverified.includes("Couldn&#x27;t verify"));
        assert(unverified.includes(">Try again<"));
        assert(!unverified.includes(">Allow<"));
        assert(!unverified.includes("Not allowed"));
        assert(!unverified.includes("Open settings"));
        const pending = page(undefined);
        assert(pending.includes(">Allow<"));
        assert(!pending.includes("Open settings"));
        for (const status of ["denied", "restricted"]) {
            const denied = page(status);
            assert(denied.includes("Not allowed"));
            // macOS never prompts again: no no-op Allow, an explanation instead.
            assert(!denied.includes(">Allow<"), status);
            assert(!denied.includes(">Try again<"), status);
            assert(
                denied.includes(
                    "Allow it in System Settings → Privacy &amp; Security → Microphone, or skip for now.",
                ),
                status,
            );
            assert(denied.includes(">Open settings<"), status);
            assert(denied.includes(">Check again<"), status);
            assert(denied.includes("Skip for now"), status);
            assert(!denied.includes("verify"));
        }
        // Open settings is the primary action. It is an opener, not a forward
        // control, so it carries no data-act; Check again does.
        assert.match(
            page("denied"),
            /<button[^>]*aria-label="Open microphone privacy settings"[^>]*>[^<]*Open settings/,
        );
        assert.match(page("denied"), /data-act="recheck"/);
    });
    test("a skipped kind that macOS still denies offers no no-op Allow", () => {
        const html = render(
            state(
                snapshot("awaiting-choices", {
                    requiredConsent: ["microphone"],
                    consent: { microphone: "denied" },
                    consentWaived: { microphone: true },
                }),
            ),
        ).html;
        assert(html.includes(">Skipped<"));
        assert(!html.includes(">Allow<"));
        assert(!html.includes("Skip for now"));
        assert(html.includes(">Open settings<"));
        assert(html.includes(">Check again<"));
    });
    test("asking macOS does not rewrite the prepared sheet's layout", () => {
        const page = (code) =>
            render(
                state(
                    snapshot(code, {
                        requiredConsent: ["microphone"],
                        consent: { microphone: "denied" },
                    }),
                ),
            ).html;
        const intro = "Your audio keeps playing with the previous version";
        // The unprepared intro paragraph must not appear and vanish around an ask.
        assert(!page("awaiting-choices").includes(intro));
        assert(!page("asking-consent").includes(intro));
        assert(page("preparing").includes(intro));
        // The denied row keeps the same explanation while it is being asked again.
        for (const code of ["awaiting-choices", "asking-consent"])
            assert(page(code).includes("or skip for now."), code);
    });
    test("waivers are per kind, shown as helper text and a quiet Skip for now", () => {
        const html = render(
            state(
                snapshot("awaiting-choices", {
                    requiredConsent: ["microphone", "application-capture"],
                    consent: { microphone: "denied" },
                    consentWaived: { "application-capture": true },
                }),
            ),
        ).html;
        // Helper text, not a button caption.
        assert(html.includes("If you skip, app audio sources stay silent"));
        // The denied microphone explains the block instead (which already offers Skip).
        assert(!html.includes("If you skip, microphone sources stay silent"));
        assert(html.includes("or skip for now."));
        assert(html.includes(">Skipped<"));
        // Only the not-yet-skipped kind offers Skip for now. A denied kind
        // offers Open settings and Check again instead of a no-op Allow; the
        // skipped kind can still be allowed.
        assert.equal((html.match(/Skip for now/g) || []).length, 1);
        assert.equal((html.match(/>Allow</g) || []).length, 1);
        assert(html.includes(">Open settings<"));
    });
    test("the sheet shows its warnings, the login switch and the device warning only on target", () => {
        const page = (extra = {}, probe = "identity-migration-required") =>
            render(state(snapshot("idle", extra), probe)).html;
        const html = page();
        for (const text of [
            "Finish updating LoopZ. Your audio keeps playing",
            "LoopZ has a new app identity.",
            "macOS will ask again for microphone and app audio access.",
            "macOS may ask you to allow LoopZ in Login Items.",
            "Start LoopZ at login",
        ])
            assert(html.includes(text), text);
        assert(!html.includes("Start LoopZ at login."), "no trailing period");
        assert(
            !html.includes("Select your LoopZ devices again"),
            "default KEEP has no device warning",
        );
        assert(
            !html.includes("We could not read your previous setting"),
            "unknown is only known after prepare",
        );
        assert(
            page({ deviceUidGeneration: "target" }).includes(
                "Select your LoopZ devices again",
            ),
        );
        assert(
            !page({ deviceUidGeneration: "legacy" }).includes(
                "Select your LoopZ devices again",
            ),
        );
        const prepared = render(
            state(
                snapshot("awaiting-choices", {
                    legacyLoginKnown: false,
                    legacyLoginObserved: "not-registered",
                    loginChoice: "off",
                }),
            ),
        ).html;
        assert(prepared.includes("We could not read your previous setting."));
        assert(prepared.includes('aria-checked="false"'));
        assert(
            render(
                state(
                    snapshot("awaiting-choices", {
                        legacyLoginKnown: true,
                        legacyLoginObserved: "enabled",
                    }),
                ),
            ).html.includes('aria-checked="true"'),
        );
        assert(
            !render(
                state(
                    snapshot("awaiting-choices", {
                        legacyLoginKnown: true,
                        legacyLoginObserved: "enabled",
                    }),
                ),
            ).html.includes("We could not read"),
        );
        const dormant = render(
            state(
                snapshot(
                    "awaiting-choices",
                    {},
                    { otherAccountsLegacyDormant: ["ben"] },
                ),
            ),
        ).html;
        assert(
            dormant.includes(
                "Other accounts on this Mac need to open LoopZ once",
            ),
        );
    });
    test("update stays disabled until every required kind is allowed or waived", () => {
        const html = (extra) =>
            render(
                state(
                    snapshot("awaiting-choices", {
                        requiredConsent: ["microphone"],
                        ...extra,
                    }),
                ),
            ).html;
        const disabled = (page) => {
            const chunk = page
                .split("<button")
                .find((part) => part.includes("Update LoopZ"));
            assert(chunk, "Update LoopZ button exists");
            return chunk.split(">")[0].includes("disabled");
        };
        assert(disabled(html({})));
        assert(disabled(html({ consent: { microphone: "unverified" } })));
        assert(!disabled(html({ consent: { microphone: "authorized" } })));
        assert(!disabled(html({ consentWaived: { microphone: true } })));
    });
    test("final-state screens carry their copy, names and one explicit action", () => {
        const page = (code, result, extra = {}) =>
            render(state(snapshot(code, extra, result))).html;
        assert(
            page("other-account-active", {
                otherAccountsLegacyActive: ["ana", "ben"],
            }).includes(
                "Sign out of ana, ben or quit LoopZ there, then try again.",
            ),
        );
        const waiver = page(
            "consent-reprompt-expected",
            {
                ok: false,
                consentWaiverRequired: true,
                requiredConsentWaivers: ["microphone"],
            },
            { requiredConsent: ["microphone"] },
        );
        assert(
            waiver.includes(
                "Allow LoopZ Engine to use the microphone to continue.",
            ),
        );
        assert(waiver.includes("If you skip, microphone sources stay silent"));
        const login = page("login-item-approval-required", {
            accountCommitted: true,
            ok: false,
        });
        for (const text of [
            "Allow LoopZ in Login Items to start it at login.",
            "Open Login Items",
            ">Keep it off<",
            ">Continue<",
        ])
            assert(login.includes(text), text);
        assert(
            page("account-finish-required", { ok: false }).includes(
                "Finish the update for this account.",
            ),
        );
        const recovery = page("recovery-required", { ok: false });
        assert(
            recovery.includes(
                "An update was interrupted. Recover to continue.",
            ),
        );
        assert(recovery.includes(">Recover<"));
        assert(
            page("identity-recovered", { ok: false }).includes(
                "The update did not finish. LoopZ restored the previous version. Nothing was lost.",
            ),
        );
        const reload = page("activation-required", {
            activationRequired: true,
        });
        assert(
            reload.includes(
                "Reload audio to finish. Sound from all apps pauses briefly.",
            ),
        );
        assert(reload.includes(">Reload audio<"));
        assert(
            page(
                "consent-reprompt-expected",
                { ok: false, rollbackCompleted: true },
                { requiredConsent: ["application-capture"] },
            ).includes(
                "LoopZ Engine was not allowed to use app audio, so LoopZ restored the previous version.",
            ),
        );
        assert(
            page("complete", {
                ok: true,
                identityMigrated: true,
                forwardOnly: true,
                preservedUserEdits: ["/Users/a/mix.json.identity-edit-1"],
            }).includes("there is no earlier version to return to"),
        );
        assert(
            page("complete", {
                ok: true,
                identityMigrated: true,
                preservedUserEdits: ["/p/x"],
            }).includes(
                "LoopZ kept a copy of a mix you changed during the update: /p/x.",
            ),
        );
        assert(
            page("complete", { ok: true, identityMigrated: true }).includes(
                "LoopZ is up to date.",
            ),
        );
        assert(
            page("retirement-pending", {
                ok: true,
                code: "legacy-helper-retirement-pending",
            }).includes(
                "An old LoopZ background item is still registered. LoopZ will retry.",
            ),
        );
        assert(
            page("committed-pending-proof", {}).includes(
                "LoopZ has not confirmed it yet",
            ),
        );
        for (const [code, text] of [
            [
                "legacy-reload-state-changed",
                "The previous audio components changed. Reinstall LoopZ before finishing setup.",
            ],
            [
                "engine-location-recovery-required",
                "An earlier update is unfinished and could not be recovered here.",
            ],
            [
                "legacy-component-untrusted",
                "LoopZ could not verify the installed audio components. Remove them and install again.",
            ],
            [
                "account-settings-conflict",
                "Some settings could not be restored. Open LoopZ again to retry.",
            ],
            [
                "account-rollback-pending",
                "Some settings could not be restored. Open LoopZ again to retry.",
            ],
        ])
            assert(page(code, {}).includes(text), code);
    });
    test("codes and paths stay out of every screen but each has a Show logs link", () => {
        const codes = [
            "other-account-active",
            "consent-reprompt-expected",
            "login-item-approval-required",
            "account-finish-required",
            "identity-recovery-required",
            "identity-recovered",
            "activation-required",
            "committed-pending-proof",
            "legacy-reload-state-changed",
            "engine-location-recovery-required",
            "legacy-component-untrusted",
            "legacy-helper-retirement-pending",
            "identity-editor-failed",
            "failed",
        ];
        for (const code of codes) {
            const { html } = render(
                state(
                    snapshot(
                        code,
                        {
                            notice: {
                                code: "identity-account-pending-quarantined",
                                path: "/Users/a/Library/x.invalid-1",
                                detail: "boom",
                            },
                        },
                        {
                            ok: false,
                            code,
                            detail: "internal detail",
                            path: "/Users/a/secret",
                        },
                    ),
                ),
            );
            const visible = html.replace(/<[^>]*>/g, " ");
            assert(!visible.includes(code) || code === "failed", code);
            assert(
                !visible.includes("internal detail") &&
                    !visible.includes("/Users/a/secret") &&
                    !visible.includes(".invalid-1") &&
                    !visible.includes("boom"),
                code,
            );
            assert(html.includes("Show logs"), `${code} offers logs`);
        }
    });
    test("adversarial native strings in every rendered field never leak a path outside the preserved sentence", () => {
        const adversarial = [
            "/tmp",
            "/etc/passwd",
            "~/x",
            "~",
            "/",
            "C:\\Users\\a",
            "\\\\server\\share",
            "../../etc",
            "./secret",
            "file:///tmp/a",
            "/Users/ana/Library/Application Support/LoopZ/routes.json",
            "btm-migration-preflight-required",
            "repair-payload-unavailable",
        ];
        const codes = [
            "idle",
            "awaiting-choices",
            "migrating",
            "asking-consent",
            "other-account-active",
            "consent-reprompt-expected",
            "consent-required",
            "login-item-approval-required",
            "login-item-unavailable",
            "account-finish-required",
            "recovery-required",
            "identity-recovered",
            "activation-required",
            "committed-pending-proof",
            "retirement-pending",
            "legacy-reload-state-changed",
            "engine-location-recovery-required",
            "legacy-component-untrusted",
            "account-settings-conflict",
            "account-rollback-pending",
            "complete",
            "failed",
            "approval-required",
        ];
        // Anything path-like in text or an attribute value.
        const pathLike = (text) =>
            /(?:^|[^A-Za-z0-9<])(?:~(?![A-Za-z0-9])|~\/|\/(?=[A-Za-z0-9._~-])|\/(?:\s|$)|[A-Za-z]:[\\/]|\\\\|\.{1,2}\/|file:)/.test(
                text,
            );
        const attributes = (html) =>
            [...html.matchAll(/\s[\w:-]+="([^"]*)"/g)].map((match) => match[1]);
        const preservedKey =
            "LoopZ kept a copy of a mix you changed during the update: {path}.";
        const sentence = (path, language) =>
            (language === "ru" ? copy[preservedKey][0] : preservedKey).replace(
                "{path}",
                path,
            );
        let rendered = 0;
        for (const language of ["en", "ru"])
            for (const bad of adversarial)
                for (const code of codes)
                    for (const withPreserved of [false, true]) {
                        // A real account name may be any short login name, so a
                        // code-like string is only injected into non-name fields.
                        const name = /^[a-z]+(-[a-z]+)+$/.test(bad)
                            ? "ana"
                            : bad;
                        const result = {
                            ok: false,
                            code: bad,
                            detail: bad,
                            path: bad,
                            otherAccountsLegacyActive: [name, "ana"],
                            otherAccountsLegacyDormant: [name, "ben"],
                            identityAccountScanWarnings: [bad],
                            requiredConsentWaivers: [bad, "microphone"],
                            requiredConsent: [bad],
                            consentWaiverRequired: true,
                            ...(withPreserved
                                ? { preservedUserEdits: [bad, bad] }
                                : {}),
                        };
                        const migration = snapshot(
                            code,
                            {
                                loginChoice: bad,
                                loginObserved: bad,
                                legacyLoginObserved: bad,
                                requiredConsent: [bad, "microphone"],
                                consent: { [bad]: bad, microphone: bad },
                                consentWaived: { [bad]: true },
                                steps: [{ id: bad, status: bad }, ...steps()],
                                notice: { code: bad, path: bad, detail: bad },
                            },
                            result,
                        );
                        const { html } = render(
                            state(migration, "identity-migration-required"),
                            language,
                        );
                        rendered += 1;
                        let rest = html;
                        if (
                            withPreserved &&
                            html.includes(sentence(bad, language))
                        ) {
                            assert.equal(
                                html.split(sentence(bad, language)).length - 1,
                                1,
                                `${code}: the sentence for ${bad} renders once`,
                            );
                            rest = html.replace(sentence(bad, language), "");
                        }
                        const where = `${language} ${code} with ${bad}`;
                        assert(
                            !pathLike(rest.replace(/<[^>]*>/g, " ")),
                            `${where}: text leaks a path :: `,
                        );
                        for (const value of attributes(rest))
                            assert(
                                !pathLike(value),
                                `${where}: attribute leaks ${value}`,
                            );
                        for (const word of [bad.replace(/^[~.]+/, "")].filter(
                            (value) => value.length > 3,
                        ))
                            assert(
                                !rest.includes(word),
                                `${where}: leaks ${word}`,
                            );
                    }
        assert(rendered >= 1000, `rendered ${rendered} combinations`);
        // The detector itself catches the single-component cases.
        for (const sample of [
            "see /tmp now",
            "x ~/x",
            "at /etc",
            "a C:\\b",
            "go ../up",
            "file:///z",
        ])
            assert(pathLike(sample), sample);
        for (const sample of [
            "Allow LoopZ Engine to use the microphone to continue.",
            "Не удалось прочитать",
            "N/A is not here".replace("N/A", "NA"),
        ])
            assert(!pathLike(sample), sample);
    });
    test("real helper replies rendered as results never leak paths or removed codes", async () => {
        const replies = JSON.parse(
            await readFile(
                new URL(
                    "../../tests/editor/fixtures/identity-editor-helper-replies.json",
                    import.meta.url,
                ),
                "utf8",
            ),
        );
        for (const [name, reply] of Object.entries(replies)) {
            const { html } = render(
                state(
                    snapshot(
                        reply.code || "complete",
                        {},
                        { ...reply, detail: "/tmp/" + name },
                    ),
                ),
            );
            const text = html.replace(/<[^>]*>/g, " ");
            assert(!text.includes("/tmp"), name);
            for (const code of unreachableCodes)
                assert(!text.includes(code), name);
        }
    });
    test("an omitted unsafe account name is always indicated, and the dormant notice follows the original inventory", () => {
        const names = (active) =>
            render(
                state(
                    snapshot(
                        "other-account-active",
                        {},
                        { ok: false, otherAccountsLegacyActive: active },
                    ),
                ),
            ).html;
        assert(
            names(["ana", "ben"]).includes(
                "Sign out of ana, ben or quit LoopZ there",
            ),
        );
        assert(
            names(["ana", "/tmp"]).includes(
                "Sign out of ana and another account or quit LoopZ there",
            ),
        );
        assert(
            names(["/etc/passwd", "ana", "~/x"]).includes(
                "ana and another account",
            ),
        );
        assert(
            names(["/tmp"]).includes(
                "Sign out of another account or quit LoopZ there",
            ),
        );
        assert(names([42, "ana"]).includes("ana and another account"));
        for (const [language, text] of [
            ["ru", "ana и другой учётной записи"],
            ["zh-CN", "ana 和另一个账户"],
        ])
            assert(
                render(
                    state(
                        snapshot(
                            "other-account-active",
                            {},
                            {
                                ok: false,
                                otherAccountsLegacyActive: ["ana", "/tmp"],
                            },
                        ),
                    ),
                    language,
                ).html.includes(text),
                language,
            );
        const notice = "Other accounts on this Mac need to open LoopZ once";
        const dormant = (list) =>
            render(
                state(
                    snapshot(
                        "awaiting-choices",
                        {},
                        { otherAccountsLegacyDormant: list },
                    ),
                ),
            ).html;
        assert(dormant(["ben"]).includes(notice));
        assert(dormant(["ben", "/tmp"]).includes(notice));
        assert(
            dormant(["/tmp"]).includes(notice),
            "all-unsafe dormant list still warns",
        );
        assert(dormant(["~/x", "/etc"]).includes(notice));
        assert(!dormant([]).includes(notice));
        // Success and sheet states use the same rule.
        assert(
            render(
                state(
                    snapshot(
                        "complete",
                        {},
                        {
                            ok: true,
                            identityMigrated: true,
                            otherAccountsLegacyDormant: ["/tmp"],
                        },
                    ),
                ),
            ).html.includes(notice),
        );
        assert(!dormant(["/tmp"]).includes("/tmp"));
    });
    test("rendering a state never sends a request: every state needs a new click", () => {
        const all = [
            ["idle", "identity-migration-required"],
            ["awaiting-choices"],
            ["migrating"],
            ["other-account-active"],
            ["consent-reprompt-expected"],
            ["login-item-approval-required"],
            ["account-finish-required"],
            ["recovery-required"],
            ["identity-recovered"],
            ["activation-required"],
            ["committed-pending-proof"],
            ["retirement-pending"],
            ["complete"],
            ["failed"],
        ];
        for (const [code, probe] of all) {
            const { calls } = render(
                state(
                    snapshot(
                        code,
                        {},
                        {
                            ok: false,
                            activationRequired: code === "activation-required",
                            consentWaiverRequired:
                                code === "consent-reprompt-expected",
                        },
                    ),
                    probe,
                ),
            );
            assert.equal(calls.length, 0, code);
        }
    });
    test("effects only log: no effect reaches a mutating request", async () => {
        const source = await readFile(
            new URL("../src/Migration.jsx", import.meta.url),
            "utf8",
        );
        const effects = [
            ...source.matchAll(/useEffect\(([\s\S]*?)\n    \}, \[/g),
        ].map((match) => match[1]);
        assert(effects.length >= 2);
        for (const body of effects)
            assert(!/send\(|requests\.|identity-migration/.test(body), body);
    });
    test("Repair and Update on a legacy install cannot reach the maintenance path with the gate on", () => {
        for (const probe of [
            "identity-migration-required",
            "consent-reprompt-expected",
            "account-finish-required",
            "identity-recovery-required",
        ]) {
            const view = state(snapshot("idle"), probe);
            view.installation.updateAvailable = true;
            assert(blocksMaintenance(view), probe);
            const html = renderSetup(view);
            assert(
                !/Repair audio|Update audio components|Install audio components/.test(
                    html,
                ),
                probe,
            );
            assert(html.includes("Finish updating LoopZ."));
        }
        assert(
            !blocksMaintenance(
                state(
                    snapshot(
                        "complete",
                        {},
                        { ok: true, identityMigrated: true },
                    ),
                ),
            ),
        );
        assert(
            !blocksMaintenance(state(snapshot("login-item-approval-required"))),
        );
    });
    test("an unread previous login setting is derived from legacyLoginKnown, absent means unknown", () => {
        assert.equal(loginUnknown({ legacyLoginKnown: false }), true);
        assert.equal(loginUnknown({}), true);
        assert.equal(loginUnknown({ legacyLoginKnown: true }), false);
        const prepared = (extra) =>
            render(state(snapshot("awaiting-choices", extra))).html;
        // No legacyLoginObserved needed: false/absent still explains itself.
        assert(
            prepared({ legacyLoginKnown: false }).includes(
                "We could not read your previous setting.",
            ),
        );
        const absent = snapshot("awaiting-choices");
        delete absent.legacyLoginKnown;
        assert(
            render(state(absent)).html.includes(
                "We could not read your previous setting.",
            ),
        );
        assert(
            !prepared({ legacyLoginKnown: true }).includes(
                "We could not read your previous setting.",
            ),
        );
    });
    test("an absent deviceUidGeneration means KEEP: no device warning (owner default)", () => {
        const html = render(
            state(snapshot("idle"), "identity-migration-required"),
        ).html;
        assert(!html.includes("Select your LoopZ devices again"));
    });
    test("switch, chip and button labels drop a trailing full stop only", () => {
        assert.equal(
            labelText("Start LoopZ at login."),
            "Start LoopZ at login",
        );
        assert.equal(
            labelText(copy["Start LoopZ at login."][0]),
            "Запускать LoopZ при входе",
        );
        assert.equal(
            labelText(copy["Start LoopZ at login."][1]),
            "登录时启动 LoopZ",
        );
        assert.equal(labelText("登录。"), "登录");
        assert.equal(labelText("Wait\uFF0E"), "Wait");
        assert.equal(labelText("Loading..."), "Loading...");
        assert.equal(labelText("Allowed"), "Allowed");
        const label = (language) =>
            render(
                state(
                    snapshot("awaiting-choices", {
                        requiredConsent: ["microphone"],
                    }),
                ),
                language,
            ).html;
        assert(!/Start LoopZ at login\./.test(label("en")));
        assert(!label("ru").includes("Запускать LoopZ при входе."));
        assert(!label("zh-CN").includes("登录时启动 LoopZ。"));
        assert(label("zh-CN").includes("登录时启动 LoopZ"));
        // The sentence copy keeps its full stop.
        assert(
            label("en").includes(
                "Allow LoopZ Engine to use the microphone to continue.",
            ),
        );
    });
    test("each consent row is a named group; its buttons and live status name the kind", () => {
        const page = (language, consent = {}) =>
            render(
                state(
                    snapshot("awaiting-choices", {
                        requiredConsent: ["microphone", "application-capture"],
                        consent,
                    }),
                ),
                language,
            ).html;
        for (const [language, index] of [
            ["en", -1],
            ["ru", 0],
            ["zh-CN", 1],
        ]) {
            const name = (key) => (index < 0 ? key : copy[key][index]);
            const html = page(language, { microphone: "unverified" });
            for (const key of [
                "Try microphone again",
                "Skip microphone for now",
                "Allow app audio",
                "Skip app audio for now",
            ])
                assert(
                    html.includes(
                        `aria-label="${name(key).replace(/'/g, "&#x27;")}"`,
                    ),
                    `${language}: ${key}`,
                );
            assert(
                !html.includes(`aria-label="${name("Allow microphone")}"`),
                "unverified offers Try again, not Allow",
            );
            assert.equal((html.match(/role="group"/g) || []).length, 2);
            assert(html.includes('aria-labelledby="lz-mig-kind-microphone"'));
            assert(
                html.includes(
                    'aria-labelledby="lz-mig-kind-application-capture"',
                ),
            );
            // Two live regions, one per row, each naming its kind and state.
            const live = [
                ...html.matchAll(
                    /role="status" aria-live="polite"[^>]*>([^<]*(?:<!-- -->)?[^<]*(?:<!-- -->)?[^<]*)</g,
                ),
            ].map((match) => match[1].replace(/<!-- -->/g, ""));
            assert.equal(live.length, 2, language);
            assert(
                live[0].startsWith(name("Microphone")) &&
                    live[1].startsWith(name("App audio")),
                live.join("|"),
            );
        }
        const denied = page("en", { microphone: "denied" });
        assert(
            denied.includes('aria-label="Open microphone privacy settings"'),
        );
        // Decorative chip is hidden from the accessibility tree; the live text carries it.
        assert(/class="lz-mig-chip"[^>]*aria-hidden="true"/.test(denied));
        assert(
            page("en", { microphone: "authorized" }).includes(
                "Microphone: Allowed",
            ),
        );
        assert(denied.includes("Microphone: Not allowed"));
    });
    test("an unverified consent row shows a localized reason and its own logs action", () => {
        const page = (kind, status, detail, language = "en") =>
            render(
                state(
                    snapshot("awaiting-choices", {
                        requiredConsent: ["microphone", "application-capture"],
                        consent: {
                            microphone: "unverified",
                            "application-capture": "unverified",
                        },
                        lastConsentResult: { kind, status, detail },
                    }),
                ),
                language,
            ).html;
        const reasons = {
            "engine-unavailable": "LoopZ could not reach LoopZ Engine.",
            timeout: "The request timed out before macOS answered.",
            unverified: "LoopZ could not confirm the answer.",
        };
        // Both spellings of the app audio kind (the native adapter says
        // "applicationCapture") attach the reason to the app audio row only.
        for (const kind of [
            "microphone",
            "application-capture",
            "applicationCapture",
        ])
            for (const [status, reason] of Object.entries(reasons)) {
                const html = page(kind, status, "Fixture validation failed.");
                const owner =
                    kind === "microphone"
                        ? "microphone"
                        : "application-capture";
                const other =
                    owner === "microphone"
                        ? "application-capture"
                        : "microphone";
                assert(html_row(html, owner).includes("Show logs"), kind);
                assert(!html_row(html, other).includes("Show logs"), kind);
                assert(html.includes(reason), `${kind} ${status}`);
                // The raw native detail is English diagnostics: never on screen.
                assert(!html.includes("Fixture validation failed."));
            }
        const mic = page("microphone", "unverified", "x");
        assert(html_row(mic, "microphone").includes("LoopZ could not confirm"));
        assert(
            !html_row(mic, "application-capture").includes(
                "LoopZ could not confirm",
            ),
        );
        const app = page("applicationCapture", "unverified", "x");
        assert(
            html_row(app, "application-capture").includes(
                "LoopZ could not confirm",
            ),
        );
        assert(
            !html_row(app, "microphone").includes("LoopZ could not confirm"),
        );
        // Unknown statuses fall back to the generic localized line.
        assert(
            page("microphone", "surprise", "x").includes(reasons.unverified),
        );
        assert(
            html_row(mic, "microphone").includes(
                'aria-label="Try microphone again"',
            ),
        );
        assert(
            html_row(mic, "microphone").includes(
                'aria-label="Skip microphone for now"',
            ),
        );
        // A row that is not unverified shows no reason, even for its own kind.
        const allowed = render(
            state(
                snapshot("awaiting-choices", {
                    requiredConsent: ["microphone"],
                    consent: { microphone: "authorized" },
                    lastConsentResult: {
                        kind: "microphone",
                        status: "engine-unavailable",
                        detail: "stale",
                    },
                }),
            ),
        ).html;
        assert(!allowed.includes("LoopZ could not reach"));
    });
    test("a consent detail with a path never reaches the screen in en, ru or zh", () => {
        const detail =
            "Engine validation failed at /Users/ana/private/LoopZ Engine.app (code -67062)";
        for (const [language, index] of [
            ["en", -1],
            ["ru", 0],
            ["zh-CN", 1],
        ]) {
            for (const status of [
                "engine-unavailable",
                "timeout",
                "unverified",
            ]) {
                const html = render(
                    state(
                        snapshot("awaiting-choices", {
                            requiredConsent: ["application-capture"],
                            consent: { "application-capture": "unverified" },
                            lastConsentResult: {
                                kind: "applicationCapture",
                                status,
                                detail,
                            },
                        }),
                    ),
                    language,
                ).html;
                for (const leak of [
                    "/Users",
                    "/ana",
                    "private/",
                    "67062",
                    "Engine.app",
                ])
                    assert(
                        !html.includes(leak),
                        `${language} ${status} leaked ${leak}`,
                    );
                const text = (key) => (index < 0 ? key : copy[key][index]);
                const reason = {
                    "engine-unavailable": "LoopZ could not reach LoopZ Engine.",
                    timeout: "The request timed out before macOS answered.",
                    unverified: "LoopZ could not confirm the answer.",
                }[status];
                assert(html.includes(text(reason)), `${language} ${status}`);
                assert(html.includes(text("Show logs")), language);
            }
        }
    });
    test("Start over is offered exactly when native cancel is accepted: a prepared record", () => {
        // Native accepts cancel only for a prepared record (identity_editor_tests.mm
        // launchReadFailure pins this); every other durable phase rejects it.
        assert.equal(cancelAvailable({ pendingPhase: "prepared" }), true);
        for (const pendingPhase of [
            "account-pending",
            "requesting",
            "committed",
            "committed-pending-proof",
            "rollback",
        ])
            assert.equal(
                cancelAvailable({ pendingPhase }),
                false,
                pendingPhase,
            );
        assert.equal(cancelAvailable({}), false);
        assert.equal(cancelAvailable(null), false);
    });
    test("every forward control carries its stable identity (data-act), in every language", () => {
        // Tools identify a control by data-act, never by its translated label.
        const label = (key, language) =>
            language === "en" ? key : copy[key][language === "ru" ? 0 : 1];
        // The enabled buttons that are not forward controls: openers and the logs link.
        const OPENERS = [
            "Show logs",
            "Open settings",
            "Open Login Items",
            "Open microphone privacy settings",
            "Open app audio privacy settings",
        ];
        const enabled = (html) =>
            [...html.matchAll(/<button\b([^>]*)>([\s\S]*?)<\/button>/g)]
                .filter((match) => !/\sdisabled(=|\s|>)/.test(match[1]))
                .filter((match) => !/role="switch"/.test(match[1]));
        const acts = (html) =>
            enabled(html)
                .map((match) => (match[1].match(/data-act="([^"]+)"/) ?? [])[1])
                .filter(Boolean);
        // Every other enabled button must be a known opener: an untagged one would be a control
        // the smoke driver cannot tell from a non-forward one.
        const untagged = (html, language) =>
            enabled(html)
                .filter((match) => !/data-act=/.test(match[1]))
                .map((match) => match[2].replace(/<[^>]*>/g, "").trim())
                .filter(
                    (text) =>
                        !OPENERS.some((key) => label(key, language) === text),
                );
        const screens = [
            [
                "sheet",
                state(snapshot("idle"), "identity-migration-required"),
                ["prepare"],
            ],
            [
                "sheet-prepared",
                state(
                    snapshot("awaiting-choices", {
                        requiredConsent: ["microphone"],
                        consent: { microphone: "authorized" },
                        pendingPhase: "prepared",
                    }),
                ),
                ["update", "cancel"],
            ],
            [
                "sheet-prepared (consent asked)",
                state(
                    snapshot("awaiting-choices", {
                        requiredConsent: ["microphone"],
                        consent: { microphone: "not-determined" },
                        pendingPhase: "prepared",
                    }),
                ),
                ["allow", "skip", "cancel"],
            ],
            [
                "recovery (interrupted)",
                state(
                    snapshot("recovery-required", {
                        pendingPhase: "requesting",
                    }),
                ),
                ["recover"],
            ],
            [
                "recovery (prepared)",
                state(
                    snapshot("recovery-required", { pendingPhase: "prepared" }),
                ),
                ["cancel"],
            ],
            [
                "failed",
                state(snapshot("failed", {}, { ok: false })),
                ["try-again"],
            ],
            [
                "account-finish",
                state(snapshot("account-finish-required", {}, { ok: false })),
                ["continue"],
            ],
            [
                "login-approval",
                state(
                    snapshot("login-item-approval-required", {}, { ok: false }),
                ),
                ["continue", "keep-off"],
            ],
            [
                "success",
                state(snapshot("complete", {}, { ok: true })),
                ["done"],
            ],
        ];
        for (const language of ["en", "ru", "zh-CN"])
            for (const [name, migration, expected] of screens) {
                const { html } = render(migration, language);
                assert.deepEqual(acts(html), expected, `${name} (${language})`);
                assert.deepEqual(
                    untagged(html, language.slice(0, 2)),
                    [],
                    `untagged enabled buttons on ${name} (${language})`,
                );
            }
    });
    test("the recovery screen offers the action native accepts for the saved phase", () => {
        const page = (pendingPhase, language = "en") =>
            render(
                state(
                    snapshot(
                        "recovery-required",
                        pendingPhase ? { pendingPhase } : {},
                        { ok: false, code: "identity-account-pending-invalid" },
                    ),
                ),
                language,
            ).html;
        const button = (html, label) =>
            [...html.matchAll(/<button\b[^>]*>[^<]*<\/button>/g)]
                .map((match) => match[0])
                .find((markup) => markup.includes(`>${label}<`));
        // A prepared record whose saved data could not be read: Start over works
        // natively (cancel), Recover is refused, so only Start over is offered.
        const prepared = page("prepared");
        assert(
            prepared.includes(
                "LoopZ could not read what it saved for this update.",
            ),
        );
        assert(button(prepared, "Start over"), "Start over is offered");
        assert(!button(prepared, "Start over").includes("disabled"));
        assert(
            !button(prepared, "Recover"),
            "Recover is refused for a prepared record",
        );
        assert(
            !prepared.includes("unavailable while the update is interrupted"),
        );
        // Interrupted, committed and account-pending updates cannot be cancelled:
        // Start over stays disabled with its visible reason, Recover is enabled.
        for (const pendingPhase of [
            "requesting",
            "committed",
            "account-pending",
            undefined,
        ]) {
            const html = page(pendingPhase);
            assert(
                html.includes(
                    "An update was interrupted. Recover to continue.",
                ),
            );
            assert(
                button(html, "Start over").includes("disabled"),
                String(pendingPhase),
            );
            assert(
                !button(html, "Recover").includes("disabled"),
                String(pendingPhase),
            );
            assert(
                html.includes(
                    "Start over is unavailable while the update is interrupted.",
                ),
                String(pendingPhase),
            );
        }
        // The prepared variant is translated.
        for (const [index, language] of [
            [0, "ru"],
            [1, "zh-CN"],
        ])
            assert(
                page("prepared", language).includes(
                    copy[
                        "LoopZ could not read what it saved for this update. Start over to try again."
                    ][index],
                ),
                language,
            );
    });
    test("an interrupted update resumes with recover, an ordinary one with continue", () => {
        assert.equal(resumesRecovery({ pendingPhase: "requesting" }), true);
        assert.equal(resumesRecovery({ pendingPhase: "committed" }), true);
        assert.equal(resumesRecovery({ pendingPhase: "prepared" }), false);
        assert.equal(
            resumesRecovery({ pendingPhase: "account-pending" }),
            false,
        );
        assert.equal(resumesRecovery({}), false);
        assert.equal(resumesRecovery(null), false);
    });
    test("every published migration state offers an enabled control that makes progress", () => {
        const states = [
            "idle",
            "preparing",
            "awaiting-choices",
            "asking-consent",
            "migrating",
            "retiring",
            "rolling-back",
            "consent-required",
            "failed",
            "cancelled",
            "recovery-required",
            "committed-pending-proof",
            "account-finish-required",
            "activation-required",
            "identity-recovered",
            "complete",
            "wrong-location",
            "identity-migration-required",
            "other-account-active",
            "login-item-unavailable",
        ];
        const phases = [
            undefined,
            "prepared",
            "account-pending",
            "requesting",
            "committed",
            "committed-pending-proof",
        ];
        const consents = [
            {},
            { microphone: "unverified" },
            { microphone: "authorized" },
            { microphone: "denied", "application-capture": "timed-out" },
            { microphone: "authorized", "application-capture": "authorized" },
        ];
        const results = [
            undefined,
            { ok: false, code: "consent-required" },
            {
                ok: false,
                code: "consent-reprompt-expected",
                consentWaiverRequired: true,
            },
            { ok: false, activationRequired: true, rollbackCompleted: true },
            {
                ok: false,
                code: "other-account-active",
                otherAccountsLegacyActive: ["a"],
            },
            { ok: true },
        ];
        const probes = [
            undefined,
            "identity-migration-required",
            "identity-recovery-required",
        ];
        // Diagnostic or informational controls never make progress.
        const passive = new Set(["Show logs", "Open settings"]);
        let shown = 0;
        for (const code of states)
            for (const pendingPhase of phases)
                for (const consent of consents)
                    for (const result of results)
                        for (const probe of probes) {
                            const html = render(
                                state(
                                    snapshot(
                                        code,
                                        {
                                            requiredConsent: [
                                                "microphone",
                                                "application-capture",
                                            ],
                                            consent,
                                            ...(pendingPhase
                                                ? { pendingPhase }
                                                : {}),
                                        },
                                        result,
                                    ),
                                    probe,
                                ),
                            ).html;
                            const screen = /data-screen="([^"]+)"/.exec(
                                html,
                            )?.[1];
                            if (!screen) continue;
                            shown += 1;
                            const buttons = [
                                ...html.matchAll(
                                    /<button([^>]*)>(.*?)<\/button>/g,
                                ),
                            ]
                                .map((match) => ({
                                    disabled: /\sdisabled(=|\s|$)/.test(
                                        match[1],
                                    ),
                                    label: match[2]
                                        .replace(/<[^>]*>/g, "")
                                        .trim(),
                                }))
                                .filter(
                                    (button) =>
                                        button.label &&
                                        !passive.has(button.label),
                                );
                            const description = JSON.stringify({
                                code,
                                pendingPhase,
                                consent,
                                result,
                                probe,
                                screen,
                                buttons,
                            });
                            // Transient work states are driven by native code; everything
                            // else (and Ask, which can be cancelled) needs a way forward.
                            if (screen === "busy" && code !== "asking-consent")
                                continue;
                            // Non-blocking notices leave the whole app usable.
                            if (
                                ["login-unavailable", "success"].includes(
                                    screen,
                                )
                            )
                                continue;
                            assert(
                                buttons.some((button) => !button.disabled),
                                "dead end: " + description,
                            );
                        }
        assert(shown > 100, `enumerated ${shown} screens`);
    });
    test("the Settings start-at-login row reports on, needs approval or off", () => {
        assert.equal(loginRowState({ registered: true }), "on");
        assert.equal(
            loginRowState({ requiresApproval: true, registered: false }),
            "needs-approval",
        );
        assert.equal(loginRowState({ registered: false }), "off");
        assert.equal(loginRowState(undefined), "off");
    });
    test("every screen renders in ru and zh without English leaking from the table", () => {
        for (const language of ["ru", "zh-CN"]) {
            const { html } = render(
                state(
                    snapshot(
                        "awaiting-choices",
                        {
                            requiredConsent: ["microphone"],
                            consent: { microphone: "denied" },
                        },
                        { otherAccountsLegacyDormant: ["ben"] },
                    ),
                ),
                language,
            );
            for (const text of [
                "LoopZ has a new app identity.",
                "Start LoopZ at login.",
                "Skip for now",
                "Update LoopZ",
                "Open settings",
            ])
                assert(!html.includes(text), `${language}: ${text}`);
            assert(
                html.includes(
                    labelText(
                        copy["Start LoopZ at login."][
                            language === "ru" ? 0 : 1
                        ],
                    ),
                ),
            );
        }
        render(state(snapshot("idle")), "en");
    });
    test("button captions are at most three words, in en, ru and zh, in every state", async () => {
        const codes = [
            "idle",
            "awaiting-choices",
            "migrating",
            "asking-consent",
            "other-account-active",
            "consent-reprompt-expected",
            "login-item-approval-required",
            "login-item-unavailable",
            "account-finish-required",
            "recovery-required",
            "identity-recovered",
            "activation-required",
            "committed-pending-proof",
            "retirement-pending",
            "complete",
            "failed",
            "approval-required",
        ];
        const captions = new Set();
        for (const language of ["en", "ru", "zh-CN"])
            for (const code of codes)
                for (const status of [
                    undefined,
                    "denied",
                    "unverified",
                    "authorized",
                ]) {
                    const { html } = render(
                        state(
                            snapshot(
                                code,
                                {
                                    requiredConsent: [
                                        "microphone",
                                        "application-capture",
                                    ],
                                    consent: { microphone: status },
                                },
                                {
                                    ok: false,
                                    activationRequired:
                                        code === "activation-required",
                                    consentWaiverRequired:
                                        code === "consent-reprompt-expected",
                                },
                            ),
                            "identity-migration-required",
                        ),
                        language,
                    );
                    for (const match of html.matchAll(
                        /<button\b[^>]*>([\s\S]*?)<\/button>/g,
                    )) {
                        const caption = match[1].replace(/<[^>]*>/g, "").trim();
                        if (!caption) continue;
                        captions.add(language + ":" + caption);
                        assert(
                            caption.split(/\s+/).length <= 3,
                            `${language} caption too long: ${caption}`,
                        );
                        assert(
                            !/[.!?]$/.test(caption),
                            `${language} sentence caption: ${caption}`,
                        );
                        assert(
                            caption.length <= 26,
                            `${language} caption too wide: ${caption}`,
                        );
                    }
                }
        assert(captions.size > 40, String(captions.size));
        const css = await readFile(
            new URL("../src/migration.css", import.meta.url),
            "utf8",
        );
        assert(/\.lz-migration button[\s\S]*white-space: nowrap/.test(css));
    });
} finally {
    await rm(temporary, { recursive: true, force: true });
}
