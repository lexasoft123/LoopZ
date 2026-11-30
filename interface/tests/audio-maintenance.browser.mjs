import { mkdir, readFile } from "node:fs/promises";
import { chromium } from "playwright-core";
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import { engineFixture } from "./fixtures.mjs";

const fixture = engineFixture();
fixture.installation = {
    checked: true,
    maintenanceAvailable: true,
    components: Object.fromEntries(
        ["engine", "driver", "service"].map((name) => [
            name,
            { state: "missing" },
        ]),
    ),
};
let outcome = {
    ok: false,
    code: "approval-required",
    detail: "Allow the LoopZ helper.",
};
let registrationStatus = 2;
let maintenancePhase = "checking";
let deferred = false;
let finishAction;
const calls = [];
const browser = await chromium.launch({
    executablePath:
        process.env.LOOPZ_CHROME ||
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    headless: true,
});
try {
    const page = await browser.newPage();
    page.setDefaultTimeout(15000);
    await page.exposeFunction("fixtureTransport", async (request) => {
        calls.push(request);
        if (request.operation === "state") return structuredClone(fixture);
        if (request.operation === "updates")
            return {
                ok: true,
                state: "current",
                currentVersion: "0.2.0",
                automatic: true,
            };
        if (request.operation === "audio-setup" && request.action === "status")
            return { ok: true, registrationStatus, maintenancePhase };
        if (request.operation === "audio-setup") {
            if (deferred)
                return new Promise((resolve) => {
                    finishAction = resolve;
                });
            if (request.action === "activate" && outcome.ok)
                fixture.installation.activationRequired = false;
            return structuredClone(outcome);
        }
        if (
            [
                "menu-context",
                "retry-session",
                "audio-maintenance-settings",
            ].includes(request.operation)
        )
            return { ok: true };
        throw Error("Unexpected operation: " + request.operation);
    });
    await page.addInitScript(() => {
        window.webkit = {
            messageHandlers: {
                loopz: {
                    postMessage: (request) => window.fixtureTransport(request),
                },
            },
        };
    });
    const url = pathToFileURL(
        new URL("../dist/index.html", import.meta.url).pathname,
    ).href;
    const settings = async () => {
        await page.goto(url);
        await page
            .getByRole("button", { name: "Settings", exact: true })
            .click();
    };
    await settings();
    await page
        .getByRole("button", { name: "Install audio components", exact: true })
        .click();
    await page.getByText("Allow the LoopZ helper.", { exact: true }).waitFor();
    await mkdir("../artifacts/audio-maintenance", { recursive: true });
    await page.screenshot({
        path: "../artifacts/audio-maintenance/approval-required.png",
    });
    await page
        .getByRole("button", {
            name: "Open audio approval settings",
            exact: true,
        })
        .click();
    assert(
        calls.some(
            (request) => request.operation === "audio-maintenance-settings",
        ),
    );
    // Approving the helper in Login Items continues the install by itself.
    const installs = () =>
        calls.filter(
            (request) =>
                request.operation === "audio-setup" &&
                request.action === "install",
        ).length;
    assert.equal(installs(), 1);
    outcome = { ok: true };
    registrationStatus = 1;
    for (let i = 0; i < 40 && installs() < 2; i++)
        await new Promise((resolve) => setTimeout(resolve, 250));
    assert.equal(installs(), 2, "install did not continue after approval");
    // Checking/re-registering is distinct from a transaction actually in flight.
    deferred = true;
    await settings();
    await page
        .getByRole("button", { name: "Install audio components", exact: true })
        .click();
    await page
        .getByRole("button", {
            name: "Checking audio setup helper…",
            exact: true,
        })
        .waitFor();
    assert.equal(
        await page
            .getByText("Maintaining audio components…", { exact: true })
            .count(),
        0,
    );
    maintenancePhase = "maintaining";
    await page
        .getByRole("button", {
            name: "Maintaining audio components…",
            exact: true,
        })
        .waitFor();
    finishAction({ ok: false, code: "helper-unavailable" });
    deferred = false;
    const helperMessage =
        "The audio setup helper could not start. Open Login Items & Extensions, turn LoopZ off and on, then retry.";
    await page.getByText(helperMessage, { exact: true }).waitFor();
    assert.equal(
        await page
            .getByText("Maintaining audio components…", { exact: true })
            .count(),
        0,
    );
    await page
        .getByRole("button", {
            name: "Open audio approval settings",
            exact: true,
        })
        .click();
    assert(
        await page
            .getByRole("button", {
                name: "Install audio components",
                exact: true,
            })
            .isEnabled(),
    );
    await page.getByRole("dialog").screenshot({
        path: "../artifacts/audio-maintenance/helper-unavailable.png",
        animations: "disabled",
    });
    // A structured operation timeout also leaves the UI responsive.
    outcome = {
        ok: false,
        code: "maintenance-timeout",
        detail: "Audio maintenance did not finish responding. It may still be running. Wait, then check audio setup before retrying.",
    };
    await page
        .getByRole("button", { name: "Install audio components", exact: true })
        .click();
    await page.getByText(outcome.detail, { exact: true }).waitFor();
    assert(
        await page
            .getByRole("button", {
                name: "Install audio components",
                exact: true,
            })
            .isEnabled(),
    );
    for (const [code, detail] of [
        [
            "maintenance-interrupted",
            "Audio maintenance did not finish responding. It may still be running. Wait, then check audio setup before retrying.",
        ],
        [
            "helper-stopping",
            "The audio helper is still stopping. Retry shortly.",
        ],
        [
            "app-registration-failed",
            "LoopZ could not register its app identity. Reopen the app and try again.",
        ],
        [
            "helper-registration-failed",
            "The registration was refused by macOS.",
        ],
    ]) {
        outcome = { ok: false, code, detail };
        await page
            .getByRole("button", {
                name: "Install audio components",
                exact: true,
            })
            .click();
        await page.getByText(detail, { exact: true }).waitFor();
        assert.equal(
            await page
                .getByRole("button", {
                    name: "Open audio approval settings",
                    exact: true,
                })
                .count(),
            0,
        );
        assert.equal(
            await page.getByText(helperMessage, { exact: true }).count(),
            0,
        );
        if (code === "maintenance-interrupted")
            await page.getByRole("dialog").screenshot({
                path: "../artifacts/audio-maintenance/uncertain-operation.png",
                animations: "disabled",
            });
    }
    outcome = { ok: true };
    for (const component of Object.values(fixture.installation.components))
        component.state = "installed";
    fixture.installation.activationRequired = true;
    fixture.installation.components.engine = { state: "missing" };
    await settings();
    await page
        .getByRole("button", { name: "Repair audio", exact: true })
        .waitFor();
    assert.equal(
        await page
            .getByRole("button", { name: "Finish audio setup", exact: true })
            .count(),
        0,
    );
    fixture.installation.components.engine = { state: "installed" };
    fixture.installation.activationRequired = false;
    fixture.installation.updateAvailable = true;
    await settings();
    await page
        .getByRole("button", { name: "Update audio components", exact: true })
        .click();
    await page
        .getByText(
            "Audio components verified. Reconnecting your saved mixes…",
            { exact: true },
        )
        .waitFor();
    assert(
        calls.some(
            (request) =>
                request.operation === "audio-setup" &&
                request.action === "update",
        ),
    );
    await page
        .getByRole("button", { name: "Repair audio", exact: true })
        .click();
    assert(
        calls.some(
            (request) =>
                request.operation === "audio-setup" &&
                request.action === "repair",
        ),
    );
    fixture.installation.updateAvailable = false;
    outcome = { ok: true, activationRequired: true };
    await settings();
    await page
        .getByRole("button", { name: "Repair audio", exact: true })
        .click();
    await page
        .getByText(
            "Audio components are installed. Choose Finish audio setup to activate the driver. Sound in other apps pauses briefly, then your saved mixes and audio selections are restored.",
            { exact: true },
        )
        .waitFor();
    assert(
        !calls.some(
            (request) =>
                request.operation === "audio-setup" &&
                request.action === "activate",
        ),
    );
    // Persisted activation marker is independent of the previous action's result.
    fixture.installation.activationRequired = true;
    fixture.snapshot.restoration = { phase: "waiting-for-driver" };
    outcome = { ok: true };
    await settings();
    await page
        .getByText(
            "Audio components are installed. Choose Finish audio setup to activate the driver. Sound in other apps pauses briefly, then your saved mixes and audio selections are restored.",
            { exact: true },
        )
        .waitFor();
    assert.equal(
        await page
            .getByRole("button", {
                name: "Retry audio connection",
                exact: true,
            })
            .count(),
        0,
    );
    await page.getByRole("dialog").screenshot({
        path: "../artifacts/audio-maintenance/activation-after-restart.png",
        animations: "disabled",
    });
    await page
        .getByRole("button", { name: "Finish audio setup", exact: true })
        .click();
    await page
        .getByText(
            "Audio components verified. Reconnecting your saved mixes…",
            { exact: true },
        )
        .waitFor();
    assert(
        calls.some(
            (request) =>
                request.operation === "audio-setup" &&
                request.action === "activate",
        ),
    );
    assert(calls.some((request) => request.operation === "retry-session"));
    fixture.installation.maintenanceAvailable = false;
    fixture.installation.maintenanceUnavailableReason = "missing-payload";
    fixture.installation.components.engine = { state: "missing" };
    await settings();
    await page
        .getByText(
            "This copy of LoopZ is incomplete. Download the full LoopZ release and replace this copy.",
            { exact: true },
        )
        .waitFor();
    assert(
        await page
            .getByRole("button", { name: "Repair audio", exact: true })
            .isDisabled(),
    );
    await mkdir("../artifacts/audio-maintenance", { recursive: true });
    await page.waitForTimeout(350);
    await page.screenshot({
        path: "../artifacts/audio-maintenance/missing-payload.png",
        animations: "disabled",
    });
    fixture.installation.maintenanceAvailable = true;
    fixture.installation.components.engine = { state: "installed" };
    fixture.snapshot.restoration = { phase: "waiting-for-driver" };
    await settings();
    const beforeRetry = calls.filter(
        (request) => request.operation === "retry-session",
    ).length;
    await page
        .getByRole("button", { name: "Retry audio connection", exact: true })
        .click();
    assert(
        calls.filter((request) => request.operation === "retry-session")
            .length > beforeRetry,
    );
    fixture.installation.maintenanceAvailable = false;
    fixture.installation.maintenanceUnavailableReason = "separate-driver";
    fixture.snapshot.restoration = { phase: "restored" };
    await settings();
    await page
        .getByText(
            "This separate routing driver layout cannot be maintained in-app. Contact support before changing audio components.",
            { exact: true },
        )
        .waitFor();
    assert.equal(
        await page
            .getByText("LoopZ setup needs attention", { exact: true })
            .count(),
        0,
    );
    assert(
        await page
            .getByRole("button", { name: "Repair audio", exact: true })
            .isDisabled(),
    );
    fixture.installation.maintenanceAvailable = true;
    fixture.installation.migrationPending = true;
    await settings();
    await page
        .getByText(
            "LoopZ keeps using the current audio engine for this setup. You do not need to do anything.",
            { exact: true },
        )
        .waitFor();
    assert.equal(
        await page
            .getByText("LoopZ setup needs attention", { exact: true })
            .count(),
        0,
    );
    await mkdir("../artifacts/engine-migration", { recursive: true });
    await page.getByRole("dialog").screenshot({
        path: "../artifacts/engine-migration/pending-chrome.png",
        animations: "disabled",
    });
    const copy = JSON.parse(
        await readFile(
            new URL("../src/locales/copy.json", import.meta.url),
            "utf8",
        ),
    );
    for (const [locale, index] of [
        ["ru", 0],
        ["zh-CN", 1],
    ]) {
        const localized = (key) => copy[key]?.[index] || key;
        await page.evaluate(
            (value) => localStorage.setItem("loopz-language", value),
            locale,
        );
        fixture.installation.migrationPending = false;
        fixture.installation.activationRequired = false;
        outcome = { ok: false, code: "helper-unavailable" };
        await page.goto(url);
        await page
            .getByRole("button", { name: localized("Settings"), exact: true })
            .click();
        await page
            .getByRole("button", {
                name: localized("Repair audio"),
                exact: true,
            })
            .click();
        await page
            .getByText(localized(helperMessage), { exact: true })
            .waitFor();
        assert(
            await page
                .getByRole("button", {
                    name: localized("Open audio approval settings"),
                    exact: true,
                })
                .isVisible(),
        );
        fixture.installation.activationRequired = true;
        await page.goto(url);
        await page
            .getByRole("button", { name: localized("Settings"), exact: true })
            .click();
        await page
            .getByRole("button", {
                name: localized("Finish audio setup"),
                exact: true,
            })
            .waitFor();
        await page
            .getByText(
                localized(
                    "Audio components are installed. Choose Finish audio setup to activate the driver. Sound in other apps pauses briefly, then your saved mixes and audio selections are restored.",
                ),
                { exact: true },
            )
            .waitFor();
        await page.getByRole("dialog").screenshot({
            path: `../artifacts/audio-maintenance/activation-${locale}.png`,
            animations: "disabled",
        });
    }
    const rollbackMessage =
        "The audio update could not finish and was undone. Your previous audio components are still installed. Choose Repair audio to try again.";
    for (const [locale, index] of [
        ["en", -1],
        ["ru", 0],
        ["zh-CN", 1],
    ]) {
        const localized = (key) =>
            index < 0 ? key : copy[key]?.[index] || key;
        await page.evaluate(
            (value) => localStorage.setItem("loopz-language", value),
            locale,
        );
        fixture.installation.activationRequired = false;
        fixture.installation.migrationPending = true;
        outcome = {
            ok: false,
            code: "audio-update-rolled-back",
            componentsReplaced: false,
            recoveryAction: "repair-audio",
            detail: rollbackMessage,
            diagnostic: "fixture: saved graph reconnecting after promotion",
        };
        await page.goto(url);
        await page
            .getByRole("button", { name: localized("Settings"), exact: true })
            .click();
        await page
            .getByText(
                localized(
                    "LoopZ keeps using the current audio engine for this setup. You do not need to do anything.",
                ),
                { exact: true },
            )
            .waitFor();
        assert.equal(await page.locator("details[open]").count(), 0);
        const retries = calls.filter(
            (request) => request.operation === "retry-session",
        ).length;
        await page
            .getByRole("button", {
                name: localized("Repair audio"),
                exact: true,
            })
            .click();
        await page
            .getByText(localized(rollbackMessage), { exact: true })
            .waitFor();
        assert.equal(
            calls.filter((request) => request.operation === "retry-session")
                .length,
            retries,
        );
        await page
            .getByText(localized("Audio setup details"), { exact: true })
            .click();
        await page.getByText(outcome.diagnostic, { exact: true }).waitFor();
        await page.getByRole("dialog").screenshot({
            path: `../artifacts/audio-maintenance/rollback-${locale}.png`,
            animations: "disabled",
        });
        const retainedMessage =
            "The audio update still needs activation. Choose Finish audio setup to complete it. Sound in other apps pauses briefly, then your saved mixes and audio selections are restored.";
        outcome = {
            ok: true,
            activationRequired: true,
            componentsReplaced: false,
        };
        await page
            .getByRole("button", {
                name: localized("Repair audio"),
                exact: true,
            })
            .click();
        await page
            .getByText(localized(retainedMessage), { exact: true })
            .waitFor();
        assert.equal(
            await page
                .getByText(
                    localized(
                        "LoopZ keeps using the current audio engine for this setup. You do not need to do anything.",
                    ),
                    { exact: true },
                )
                .count(),
            0,
        );
        assert.equal(
            calls.filter((request) => request.operation === "retry-session")
                .length,
            retries,
        );
        await page
            .getByRole("button", {
                name: localized("Finish audio setup"),
                exact: true,
            })
            .waitFor();
        await page.getByRole("dialog").screenshot({
            path: `../artifacts/audio-maintenance/retained-${locale}.png`,
            animations: "disabled",
        });
        // A fresh settings view must recover retained-update wording from the
        // activation marker plus the manifest's still-available update.
        fixture.installation.activationRequired = true;
        fixture.installation.updateAvailable = true;
        await page.goto(url);
        await page
            .getByRole("button", { name: localized("Settings"), exact: true })
            .click();
        await page
            .getByText(localized(retainedMessage), { exact: true })
            .waitFor();
        fixture.installation.updateAvailable = false;
        outcome = { ok: true, componentsReplaced: true };
        await page
            .getByRole("button", {
                name: localized("Finish audio setup"),
                exact: true,
            })
            .click();
        await page
            .getByText(
                localized(
                    "Audio components verified. Reconnecting your saved mixes…",
                ),
                { exact: true },
            )
            .waitFor();
        assert.equal(
            calls.filter((request) => request.operation === "retry-session")
                .length,
            retries + 1,
        );
        outcome = { ok: true, componentsReplaced: false };
        await page
            .getByRole("button", {
                name: localized("Repair audio"),
                exact: true,
            })
            .click();
        await page
            .getByText(
                localized(
                    "The audio components were not replaced. Choose Repair audio to try again.",
                ),
                { exact: true },
            )
            .waitFor();
        assert.equal(
            calls.filter((request) => request.operation === "retry-session")
                .length,
            retries + 1,
        );
        const permissionMessage =
            "The audio update was undone because an audio permission changed. Open System Settings > Privacy & Security, check LoopZ permissions, then choose Repair audio.";
        outcome = {
            ok: false,
            code: "audio-update-rolled-back",
            detail: permissionMessage,
            diagnostic: "microphone permission lost",
        };
        await page
            .getByRole("button", {
                name: localized("Repair audio"),
                exact: true,
            })
            .click();
        await page
            .getByText(localized(permissionMessage), { exact: true })
            .waitFor();
    }
    console.log(
        "PASS: native maintenance actions, approval, update, repair and explicit audio activation UI",
    );
} finally {
    await browser.close();
}
