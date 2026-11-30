import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { transform } from "esbuild";
import copy from "../src/locales/copy.json" with { type: "json" };
import { migrationRenderer } from "./migration-render-fixture.mjs";
import { defaultsUncertain } from "../src/migration.js";
const localized = (key, language) =>
    language === "en" ? key : copy[key][language === "ru" ? 0 : 1];
const visible = (html) =>
    html
        .replace(/&#x27;|&#39;/g, "'")
        .replace(/&quot;/g, '"')
        .replace(/&gt;/g, ">")
        .replace(/&lt;/g, "<")
        .replace(/&amp;/g, "&");

test("a shared Setup note leaves the second account's finish sheet actionable", async () => {
    const renderer = await migrationRenderer();
    try {
        for (const language of ["en", "ru", "zh-CN"]) {
            const sent = [];
            const rendered = renderer.render(
                {
                    identityMigration: {
                        state: "legacy-items-remain",
                        result: {
                            ok: true,
                            sharedSetup: true,
                            legacyItemsRemain: true,
                        },
                    },
                    installation: {
                        identityMigrationState: "account-finish-required",
                    },
                },
                (request) => {
                    sent.push(request);
                    return Promise.resolve({ ok: true });
                },
                language,
            );
            assert(rendered.html.includes('data-screen="sheet"'));
            assert(
                !rendered.html.includes(
                    "audio keeps playing with the previous version",
                ),
            );
            assert(
                !rendered.html.includes('data-screen="legacy-items-remain"'),
            );
            assert.equal(
                rendered.buttons.filter(
                    (b) => b["data-act"] === "prepare" && !b.disabled,
                ).length,
                1,
            );
            await rendered.buttons
                .find((b) => b["data-act"] === "prepare")
                .onClick();
            assert.equal(
                sent.find(
                    (message) => message.operation === "identity-migration",
                ).request.accountFinish,
                true,
            );
        }
    } finally {
        await renderer.close();
    }
});

test("every user-visible migration.js literal has Russian and Chinese copy", async () => {
    // esbuild removes comments and standardises literal quoting. State/protocol
    // keys begin lowercase; all sentence/name literals begin with a capital.
    const source = await readFile(
        new URL("../src/migration.js", import.meta.url),
        "utf8",
    );
    const compiled = await transform(source, {
        loader: "js",
        legalComments: "none",
    });
    const keys = new Set(
        [...compiled.code.matchAll(/"((?:\\.|[^"\\])*)"/g)]
            .map((match) => JSON.parse(match[0]))
            .filter((value) => /^[A-Z]/.test(value)),
    );
    keys.add("{names} and another account");
    keys.add("another account");
    assert(keys.size > 50);
    for (const key of keys) {
        assert(copy[key], `missing migration copy: ${key}`);
        assert.equal(copy[key].length, 2, key);
        assert(
            copy[key].every(
                (value) => typeof value === "string" && value && value !== key,
            ),
            key,
        );
    }
});

test("one defaults-warning rule covers every screen and cancellation evidence in all locales", async () => {
    const renderer = await migrationRenderer();
    const states = [
        "activation-required",
        "legacy-reload-required",
        "update-rolled-back",
        "audio-not-ready",
        "recovery-required",
        "identity-restored",
        "identity-recovered",
        "complete",
        "legacy-items-remain",
        "retirement-pending",
        "awaiting-choices",
    ];
    const key =
        "Your Mac's default sound devices may have changed; check Sound settings.";
    try {
        for (const language of ["en", "ru", "zh-CN"])
            for (const state of states)
                for (const flag of [
                    "false",
                    "cancelled",
                    "notice",
                    "nested",
                    "committed",
                    "durable",
                ]) {
                    const evidence =
                        flag === "false"
                            ? { audioDefaultsPreserved: false }
                            : flag === "cancelled"
                              ? {
                                    audioDefaultsPreserved: true,
                                    audioDefaultsRestorationCancelled: true,
                                }
                              : flag === "notice"
                                ? {
                                      audioDefaultsPreserved: true,
                                      notices: [
                                          "audio-default-restoration-cancelled",
                                      ],
                                  }
                                : flag === "nested"
                                  ? {
                                        migrationResult: {
                                            audioDefaultsPreserved: false,
                                        },
                                    }
                                  : {};
                    const result = {
                        ok: true,
                        ...evidence,
                        ...(state === "legacy-items-remain"
                            ? {
                                  accountCommitted: flag !== "durable",
                                  sharedSetup: flag === "durable",
                                  legacyItemsRemain: true,
                              }
                            : {}),
                        ...(state === "activation-required"
                            ? { ok: false, activationRequired: true }
                            : {}),
                    };
                    const snapshot = {
                        version: 1,
                        state,
                        busy: false,
                        result,
                        steps: [],
                        requiredConsent: [],
                        consent: {},
                        consentWaived: {},
                        ...(flag === "committed"
                            ? {
                                  committedResult: {
                                      audioDefaultsPreserved: false,
                                  },
                              }
                            : {}),
                        ...(flag === "durable"
                            ? { lastResult: { audioDefaultsPreserved: false } }
                            : {}),
                        ...(state === "legacy-reload-required"
                            ? {
                                  audioRestoreRequired: true,
                                  pendingPhase: "requesting",
                              }
                            : {}),
                    };
                    const envelope = {
                        identityMigration: snapshot,
                        installation: {
                            identityMigrationState:
                                "identity-migration-required",
                        },
                    };
                    const { html } = renderer.render(
                        envelope,
                        () => Promise.resolve({ ok: true }),
                        language,
                    );
                    const phrase =
                        language === "en"
                            ? key
                            : copy[key][language === "ru" ? 0 : 1];
                    assert.equal(
                        (html.match(/data-defaults-warning/g) || []).length,
                        1,
                        `${state}/${flag}/${language}`,
                    );
                    assert(
                        html
                            .replace(/&#x27;/g, String.fromCharCode(39))
                            .includes(phrase),
                        `${state}/${flag}/${language}`,
                    );
                    assert(
                        !visible(html).includes(
                            localized(
                                "Audio was too slow to start. Nothing was changed. Try again in a few minutes.",
                                language,
                            ),
                        ),
                    );
                    assert(defaultsUncertain(snapshot));
                }
    } finally {
        await renderer.close();
    }
});

test("timeout outcomes never claim restoration or offer migration retry", async () => {
    const renderer = await migrationRenderer();
    try {
        for (const language of ["en", "ru", "zh-CN"])
            for (const code of [
                "maintenance-timeout",
                "maintenance-interrupted",
                "helper-unavailable",
            ])
                for (const failed of [1, 2]) {
                    const snapshot = {
                        state: "recovery-required",
                        pendingPhase: "requesting",
                        outcomeUnknown: true,
                        busy: false,
                        failedAttempt: { attemptCount: failed },
                        result: { ok: false, code },
                    };
                    const rendered = renderer.render(
                        { identityMigration: snapshot, installation: {} },
                        () => Promise.resolve({ ok: true }),
                        language,
                    );
                    assert.deepEqual(
                        rendered.buttons
                            .filter((b) => b["data-act"] && !b.disabled)
                            .map((b) => b["data-act"]),
                        code === "helper-unavailable"
                            ? ["check-unknown", "login-settings"]
                            : ["check-unknown"],
                    );
                    for (const forbidden of [
                        "The previous version of LoopZ was put back. Your mixes were kept. You can try the update again.",
                        "The update could not finish, so LoopZ put the previous version back. Reload audio once more to restore it. Sound from all apps pauses briefly.",
                    ])
                        assert(
                            !visible(rendered.html).includes(
                                localized(forbidden, language),
                            ),
                            `${language}: ${forbidden}`,
                        );
                    const key =
                        code === "helper-unavailable"
                            ? "Allow LoopZ in System Settings > General > Login Items & Extensions, then try again."
                            : "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.";
                    assert(
                        visible(rendered.html).includes(
                            language === "en"
                                ? key
                                : copy[key][language === "ru" ? 0 : 1],
                        ),
                    );
                }
    } finally {
        await renderer.close();
    }
});

test("a durable restart stop survives a later local read error", async () => {
    const renderer = await migrationRenderer();
    try {
        for (const language of ["en", "ru", "zh-CN"]) {
            const snapshot = {
                state: "recovery-required",
                pendingPhase: "prepared",
                lastResult: {
                    ok: false,
                    code: "audio-not-ready",
                    restartRequired: true,
                    audioDefaultsPreserved: false,
                },
                result: { ok: false, code: "identity-account-pending-invalid" },
                actionPolicy: {
                    continue: false,
                    recover: false,
                    cancel: false,
                },
            };
            const rendered = renderer.render(
                { identityMigration: snapshot, installation: {} },
                () => Promise.resolve({ ok: true }),
                language,
            );
            assert.deepEqual(
                rendered.buttons.filter((b) => b["data-act"] && !b.disabled),
                [],
            );
            const key =
                "Audio is still too slow to start. Restart your Mac, then open LoopZ to finish updating.";
            assert(
                rendered.html.includes(
                    language === "en"
                        ? key
                        : copy[key][language === "ru" ? 0 : 1],
                ),
            );
            assert(rendered.html.includes("data-defaults-warning"));
        }
    } finally {
        await renderer.close();
    }
});

test("unknown checks, non-final replies and interrupted copy have non-vacuous locale contracts", async () => {
    const renderer = await migrationRenderer();
    const fresh =
        "Audio was too slow to start. Nothing was changed. Try again in a few minutes.";
    const interrupted =
        "The last attempt did not finish. Try again in a few minutes.";
    const wait =
        "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.";
    const ready =
        "The check finished. You can choose Restore and reload. Sound from all apps pauses, and this can take several minutes.";
    try {
        for (const language of ["en", "ru", "zh-CN"]) {
            for (const isInterrupted of [false, true]) {
                const snapshot = {
                    state: "audio-not-ready",
                    pendingPhase: "prepared",
                    interrupted: isInterrupted,
                    result: {
                        ok: false,
                        code: "audio-not-ready",
                        audioDefaultsPreserved: true,
                        legacyServicesRestored: true,
                        savedGraphPreserved: true,
                    },
                };
                const rendered = renderer.render(
                    { identityMigration: snapshot },
                    () => Promise.resolve({ ok: true }),
                    language,
                );
                assert(
                    visible(rendered.html).includes(
                        localized(
                            isInterrupted ? interrupted : fresh,
                            language,
                        ),
                    ),
                );
                assert.equal(
                    visible(rendered.html).includes(localized(fresh, language)),
                    !isInterrupted,
                );
                for (const missingProof of [
                    "legacyServicesRestored",
                    "savedGraphPreserved",
                ]) {
                    const unconfirmed = structuredClone(snapshot);
                    delete unconfirmed.result[missingProof];
                    const uncertain = renderer.render(
                        { identityMigration: unconfirmed },
                        () => Promise.resolve({ ok: true }),
                        language,
                    );
                    assert(
                        !visible(uncertain.html).includes(
                            localized(fresh, language),
                        ),
                    );
                }
            }
            for (const code of [
                "maintenance-timeout",
                "maintenance-interrupted",
                "audio-maintenance-busy",
                "busy",
                "incomplete-app",
                "app-registration-failed",
                "audio-maintenance-failed",
                "helper-unavailable",
            ])
                for (const checked of [false, true]) {
                    const messages = [];
                    const snapshot = {
                        state: "outcome-unknown",
                        pendingPhase: "requesting",
                        outcomeUnknown: true,
                        audioRestoreRequired: true,
                        recoveryCheckedIdle: checked,
                        result: { ok: false, code },
                    };
                    const rendered = renderer.render(
                        { identityMigration: snapshot },
                        (message) => {
                            messages.push(message);
                            return Promise.resolve(snapshot);
                        },
                        language,
                    );
                    const ids = rendered.buttons
                        .filter((b) => b["data-act"] && !b.disabled)
                        .map((b) => b["data-act"]);
                    assert.deepEqual(
                        ids,
                        checked
                            ? ["check-unknown", "restore-unknown"]
                            : code === "helper-unavailable"
                              ? ["check-unknown", "login-settings"]
                              : ["check-unknown"],
                    );
                    const key = checked
                        ? ready
                        : code === "helper-unavailable"
                          ? "Allow LoopZ in System Settings > General > Login Items & Extensions, then try again."
                          : wait;
                    assert(
                        visible(rendered.html).includes(
                            localized(key, language),
                        ),
                    );
                    await rendered.buttons
                        .find((b) => b["data-act"] === "check-unknown")
                        .onClick();
                    assert.deepEqual(
                        messages.find(
                            (m) => m.operation === "identity-migration",
                        ).request,
                        { action: "status", checkHelper: true },
                    );
                }
            const note = renderer.render(
                {
                    identityMigration: {
                        state: "legacy-items-remain",
                        result: {
                            ok: true,
                            sharedSetup: true,
                            legacyItemsRemain: true,
                        },
                    },
                },
                () => Promise.resolve({ ok: true }),
                language,
            );
            const pane =
                language === "en"
                    ? "Login Items & Extensions"
                    : language === "ru"
                      ? "Объекты входа и расширения"
                      : "登录项与扩展";
            assert(
                visible(note.html).includes(
                    localized("Open Login Items & Extensions", language),
                ),
            );
            assert(
                visible(note.html).split(pane).length >= 3,
                `${language}: setting name in note and button`,
            );
        }
    } finally {
        await renderer.close();
    }
});
