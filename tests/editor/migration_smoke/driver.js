// Page-side driver for the production-wired migration smoke test
// (tests/editor/webkit_migration_smoke_tests.mm). It runs inside the real
// interface bundle in a real WKWebView. Controls are found and clicked by
// ACCESSIBLE NAME (the localized aria-label or visible text, never by class or
// markup), and every settled screen is checked against the invariants below.
//
// Forward/exit rule (decided here, see docs/validation.md):
//   - A settled screen that takes over the workspace must expose at least one
//     ENABLED forward/exit control. A forward control declares itself in markup
//     (data-act, a stable identity that is never translated); the login switch,
//     "Show logs" and the System Settings openers carry none, so they do not count.
//   - A busy screen ("preparing", "migrating", ...) may disable everything but
//     "Show logs" while native work is running, but must offer "Show logs" and
//     must leave the busy state within the phase timeout (checked by waitFor).
//     While a consent request is outstanding, "Cancel" must be enabled.
//   - An informational banner (login unavailable, retirement pending) must not
//     take over the workspace. "success" and "login-approval" are held to the
//     forward/exit rule above (Done, Continue, Keep it off).
// Screen text rule: no filesystem path, bundle/launchd identifier, raw native
// code or raw native detail may appear anywhere on the page except inside the
// logs panel (which exists to show technical detail).
(() => {
    const S = (window.__smoke = {});
    S.violations = [];
    S.copy = {};
    S.locale = "en";
    S.sentinels = [];
    const norm = (value) =>
        String(value ?? "")
            .replace(/\s+/g, " ")
            .trim();
    S.init = (copy, locale, sentinels) => {
        S.copy = copy;
        S.locale = locale;
        S.sentinels = sentinels;
    };
    // Same lookup as interface/src/i18n.js t(), including {variables}.
    const untranslated = new Set();
    S.T = (key, variables) => {
        // A key missing from the copy table renders in English in ru/zh: say so.
        if (S.locale !== "en" && !S.copy[key] && !untranslated.has(key)) {
            untranslated.add(key);
            S.native("step", { name: `UNTRANSLATED (${S.locale}): ${key}` });
        }
        const text =
            S.locale === "en"
                ? key
                : (S.copy[key] || [])[S.locale === "ru" ? 0 : 1] || key;
        return variables
            ? text.replace(/\{(\w+)\}/g, (match, name) =>
                  Object.hasOwn(variables, name)
                      ? String(variables[name])
                      : match,
              )
            : text;
    };
    // Switch and button labels drop a final full stop (see migration.js labelText).
    S.L = (key, variables) =>
        S.T(key, variables).replace(/(?<![.…])[.。．]$/u, "");
    S.native = (cmd, args = {}) =>
        window.webkit.messageHandlers.smoke.postMessage({ cmd, ...args });
    S.step = (name) => S.native("step", { name });

    // ---- accessible names ----------------------------------------------
    const textOf = (element) => {
        let out = "";
        const walk = (node) => {
            if (node.nodeType === 3) out += node.textContent;
            else if (node.nodeType === 1) {
                if (node.getAttribute("aria-hidden") === "true") return;
                for (const child of node.childNodes) walk(child);
            }
        };
        walk(element);
        return norm(out);
    };
    S.name = (element) => {
        const labelledby = element.getAttribute("aria-labelledby");
        if (labelledby)
            return norm(
                labelledby
                    .split(/\s+/)
                    .map((id) =>
                        textOf(document.getElementById(id) || document.body),
                    )
                    .join(" "),
            );
        const label = element.getAttribute("aria-label");
        if (label !== null) return norm(label);
        return textOf(element) || norm(element.getAttribute("title"));
    };
    const visible = (element) => {
        const box = element.getBoundingClientRect();
        const style = getComputedStyle(element);
        return (
            box.width > 0 &&
            box.height > 0 &&
            style.visibility !== "hidden" &&
            style.display !== "none" &&
            !element.closest("[aria-hidden='true']")
        );
    };
    const enabled = (element) =>
        !element.disabled && element.getAttribute("aria-disabled") !== "true";
    const CONTROLS =
        "button, [role='button'], [role='switch'], a[href], [role='link']";
    S.controls = (root = document) =>
        [...root.querySelectorAll(CONTROLS)].filter(visible).map((element) => ({
            element,
            name: S.name(element),
            enabled: enabled(element),
        }));
    const describe = (list) =>
        list
            .map((c) => `${c.enabled ? "" : "(disabled) "}"${c.name}"`)
            .join(", ");
    S.find = (name, root = document) => {
        const list = S.controls(root);
        const hits = list.filter((c) => c.name === name);
        if (hits.length !== 1)
            throw new Error(
                `expected exactly one control named "${name}" but found ${hits.length}. ` +
                    `Visible controls: ${describe(list)}. Screen: ${S.screen()}`,
            );
        return hits[0];
    };
    S.has = (name, root = document) =>
        S.controls(root).some((c) => c.name === name);
    S.isEnabled = (name, root = document) => {
        const hits = S.controls(root).filter((c) => c.name === name);
        return hits.length === 1 && hits[0].enabled;
    };
    S.sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
    S.screen = () =>
        document.querySelector("[data-screen]")?.dataset.screen ?? null;
    S.waitFor = async (predicate, what, ms = 20000) => {
        const end = Date.now() + ms;
        let failure;
        while (Date.now() < end) {
            S.assertClean();
            try {
                // A predicate may be async (it asks native): its PROMISE is always truthy,
                // so the value must be awaited before it is judged.
                const value = await predicate();
                failure = undefined;
                if (value) return value;
            } catch (error) {
                failure = error;
            }
            await S.sleep(25);
        }
        throw new Error(
            `timed out waiting for ${typeof what === "function" ? what() : what}. Screen: ${S.screen()}. Controls: ` +
                `${describe(S.controls())}. Text: ${norm(document.body.innerText).slice(0, 700)}` +
                (failure !== undefined
                    ? ` (last error: ${failure?.message ?? failure})`
                    : ""),
        );
    };
    S.settings = { requestWait: 2000 };
    // The native identity requests (and how native answered) sent since `since`, once
    // they have all finished. With `expect` set (a forward control of an update screen),
    // an empty result is not accepted until `S.settings.requestWait` ms have passed, so a
    // slow message is not mistaken for no message; without it (Done, Show logs, closing the
    // Logs panel, a switch draft) an empty list is returned after a short quiet period.
    S.requestsSince = async (since, { expect = false } = {}) => {
        const start = Date.now();
        const end = start + 75000;
        let quiet = 0;
        while (Date.now() < end) {
            const tap = await S.native("tap", { since });
            if (tap.inflight > 0) quiet = 0;
            else if (tap.entries.length) {
                if (++quiet >= 3) return tap.entries;
            } else if (expect) {
                if (Date.now() - start >= S.settings.requestWait) return [];
            } else if (++quiet >= 5) return [];
            await S.sleep(25);
        }
        throw new Error("a native identity request never finished");
    };
    // Screens on which a settled screen must offer a natively ACCEPTED forward control:
    // everything that is not transient (busy), terminal (success) or informational.
    const NEEDS_FORWARD = (screen) =>
        screen &&
        ![
            "busy",
            "success",
            "login-unavailable",
            "retirement-pending",
        ].includes(screen);
    // What a FORWARD control must send. A forward control declares its identity in markup
    // (data-act, never its translated label), so en, ru and zh are checked identically. FORWARD
    // maps (screen, data-act) to the alternative EXACT ordered sequences of identity requests it
    // must send ("action" or "action:kind"); a control that is not listed fails loudly. Two
    // identities depend on context: "update" and "reload" follow the saved record's phase (read
    // from the real pending file by native, not from the page), and "retry" repeats the last
    // request that was sent before the click.
    const only =
        (...sequence) =>
        () => [sequence];
    const resumes = (phase) =>
        !!phase && phase !== "prepared" && phase !== "account-pending";
    const FORWARD = {
        sheet: { prepare: only("prepare") },
        "sheet-prepared": {
            allow: ({ kind }) => [[`ask:${kind}`]],
            // Check again on a denied row asks once, like Allow (macOS shows no prompt).
            recheck: ({ kind }) => [[`ask:${kind}`]],
            skip: ({ kind }) => [[`waive:${kind}`]],
            update: ({ phase, debt }) => [
                [resumes(phase) || debt ? "recover" : "continue"],
            ],
            cancel: only("cancel"),
        },
        busy: { cancel: only("cancel") },
        recovery: {
            recover: only("recover"),
            "check-unknown": only("status"),
            "login-settings": only(),
            "restore-unknown": only("recover"),
            cancel: only("cancel"),
        },
        failed: { "try-again": only("prepare") },
        "other-account-active": { "try-again": only("continue") },
        "consent-rolled-back": { "try-again": only("prepare") },
        recovered: { "try-again": only("prepare") },
        restored: { "try-again": only("prepare") },
        "rolled-back": {
            "finish-restoring": only("recover"),
            "restore-audio": only("recover"),
            "retry-update": only("continue"),
            cancel: only("cancel"),
        },
        "audio-not-ready": {
            cancel: only("cancel"),
            recover: only("recover"),
            "try-audio-again": () => [["continue"], ["recover"]],
            "check-restart": () => [["continue"], ["recover"]],
        },
        "account-finish": { continue: only("continue") },
        "committed-pending-proof": { continue: only("continue") },
        "activation-required": {
            reload: ({ phase }) => [
                [phase === "prepared" ? "continue" : "recover"],
            ],
        },
        "login-approval": {
            continue: only("continue"),
            "keep-off": only("login-choice", "continue"),
        },
        success: { done: only() }, // dismissing the banner sends nothing
        "legacy-items-remain": { done: only() },
        "retirement-pending": {
            continue: only("continue"),
            "keep-off": only("login-choice", "continue"),
        },
    };
    const key = (request) =>
        request.kind ? `${request.action}:${request.kind}` : request.action;
    const sequences = async (element, screen) => {
        const act = element.getAttribute("data-act");
        const facts = await S.native("facts");
        const context = {
            kind: element.closest("[data-kind]")?.dataset?.kind,
            phase: facts.pendingPhase,
            debt: facts.audioRestoreRequired === true,
        };
        if (act === "retry") {
            // The product re-sends only the single request that failed (never a whole batch),
            // so Retry must repeat the last request, and that request must really have failed.
            const last = (await S.native("tap", { since: 0 })).entries.at(-1);
            if (!last?.refused && last?.state !== "failed")
                throw new Error(
                    `"retry" on ${screen} has no failed request to repeat (last: ${last ? key(last) : "none"})`,
                );
            return [[key(last)]];
        }
        const make = FORWARD[screen]?.[act];
        if (!make)
            throw new Error(
                `forward control "${act}" on ${screen} has no expectation: add it to FORWARD`,
            );
        if (["allow", "recheck", "skip"].includes(act) && !context.kind)
            throw new Error(
                `consent control "${act}" is not inside a data-kind group`,
            );
        return make(context);
    };
    // A real, hit-tested click on a control found by its accessible name. The click is
    // DRIVEN through the real bridge: unless `refuses` is set, every identity request it
    // sends must be accepted by native (a top-level ok:false reply, such as
    // invalid-identity-transition, fails here).
    //
    // PROOF that a screen is not a dead end is recorded ONLY when the control is a forward
    // control (data-act) inside the migration screen's region, the screen needs one, and the
    // COMPLETED, native-ACCEPTED identity requests since the click are exactly one of the
    // expected sequences for that (screen, control, kind). No request, a missing
    // continuation, an extra or reordered request, or another control's action fails the
    // click. A control without data-act (closing Logs, Show logs, a switch) records nothing.
    // `wait: false` skips the wait for native (an Ask deliberately left outstanding).
    S.click = async (name, root = document, opts = {}) => {
        const target = await S.waitFor(() => {
            const found = S.find(name, root);
            return found.enabled ? found : null;
        }, `an enabled control named "${name}"`);
        const element = target.element;
        element.scrollIntoView({ block: "center" });
        const box = element.getBoundingClientRect();
        const x = box.left + box.width / 2;
        const y = box.top + box.height / 2;
        const hit = document.elementFromPoint(x, y);
        // Nothing may cover a control, the first-run welcome card included.
        if (!hit || !(hit === element || element.contains(hit)))
            throw new Error(
                `"${name}" is covered by ${hit?.tagName}.${hit?.className} at (${x}, ${y})`,
            );
        const screen = S.screen();
        const region = S.region();
        // Read the control's identity BEFORE the click: a click that changes screens unmounts
        // or reuses the node, so afterwards it is no longer in the region and may carry another
        // control's data-act.
        const act = element.getAttribute("data-act");
        const inRegion = !!region?.contains(element);
        const isSwitch = element.getAttribute("role") === "switch";
        const forward = inRegion && !!act;
        const expected =
            forward && opts.wait !== false
                ? await sequences(element, screen)
                : null;
        const since = (await S.native("tap", { since: 1e9 })).count;
        S.native("step", { name: `click "${name}" on ${screen}` });
        element.click();
        if (opts.wait === false) return;
        const requests = await S.requestsSince(since, {
            expect: !!expected?.some((sequence) => sequence.length),
        });
        // A control without data-act is not forward and must not drive the migration. The one
        // exception is the login switch: on a prepared update it sends exactly one login choice.
        const sent = requests.map(key);
        if (
            inRegion &&
            !act &&
            sent.length &&
            !(isSwitch && sent.join() === "login-choice")
        )
            throw new Error(
                `"${name}" on ${screen} sent [${sent}] but declares no data-act`,
            );
        const refused = requests.filter((request) => request.refused);
        if (opts.refuses) {
            if (!refused.length)
                throw new Error(
                    `"${name}" on ${screen} should have been refused by native`,
                );
            return;
        }
        if (refused.length)
            throw new Error(
                `native refused "${name}" on ${screen}: ` +
                    refused.map((r) => `${key(r)} -> ${r.code}`).join(", "),
            );
        if (!expected) return;
        if (!sent.length && expected.every((sequence) => sequence.length))
            throw new Error(
                `"${name}" is a forward control on ${screen} but sent no identity request`,
            );
        const exact = expected.some(
            (sequence) =>
                sequence.length === sent.length &&
                sequence.every((step, index) => step === sent[index]),
        );
        if (!exact || !requests.every((request) => request.done))
            throw new Error(
                `"${name}" on ${screen} sent [${sent.join(", ")}] but expected exactly ` +
                    expected
                        .map((sequence) => `[${sequence.join(", ")}]`)
                        .join(" or ") +
                    ", all completed and accepted",
            );
        if (NEEDS_FORWARD(screen)) await S.native("proof", { screen });
    };

    // ---- screens and rows ------------------------------------------------
    S.region = () => document.querySelector("[data-screen]");
    S.regionText = () => norm(S.region()?.innerText);
    S.row = (kind) => document.querySelector(`[data-kind="${kind}"]`);
    S.rowText = (kind) => norm(S.row(kind)?.innerText);
    S.chip = (kind) =>
        norm(S.row(kind)?.querySelector(".lz-mig-chip")?.textContent);
    S.expectRow = (kind, chip, ms) =>
        S.waitFor(
            () => S.chip(kind) === S.L(chip),
            () =>
                `row ${kind} to read "${S.L(chip)}" (reads "${S.chip(kind)}")`,
            ms,
        );

    // ---- invariants ----------------------------------------------------------
    const RAW = [
        /\/Users\//,
        /\/Library\//,
        /\/Applications\//,
        /\/private\//,
        /\/var\//,
        /\/tmp\//,
        /\bfile:\/\//,
        /\.app\b/i,
        /\.plist\b/i,
        /com\.lexasoft/i,
        /io\.s-dev/i,
        /SMAppService/,
        /posix-spawn/i,
        /launchctl/i,
        /\bXPC\b/,
        /\bNSError\b/,
        /Error Domain=/,
        /\berrno\b/i,
        /\b(?:identity|login-item|consent|maintenance|helper|account|legacy|recovery|engine|app|invalid|wrong|approval|committed|retirement|activation|awaiting|asking)-[a-z]+(?:-[a-z]+)*\b/,
    ];
    // Every visible-or-assistive text node of the page minus the logs panel,
    // joined with spaces so adjacent elements never fuse into a false match, plus
    // the attributes a screen reader or tooltip could expose.
    const pageText = () => {
        const parts = [];
        const walk = (node) => {
            if (node.nodeType === 3) {
                parts.push(node.textContent);
            } else if (node.nodeType === 1) {
                if (node.matches(".lz-log-panel, script, style")) return;
                for (const attribute of [
                    "aria-label",
                    "title",
                    "alt",
                    "placeholder",
                    "value",
                ])
                    if (node.hasAttribute(attribute))
                        parts.push(node.getAttribute(attribute));
                for (const child of node.childNodes) walk(child);
            }
        };
        walk(document.body);
        return norm(parts.join(" "));
    };
    S.pageText = pageText;
    // The first-run welcome card ("New to LoopZ?") is part of the page text.
    S.tourCardVisible = () => pageText().includes(S.T("New to LoopZ?"));
    // A string the page must show, translated: the English key is a failure in
    // ru/zh even when the copy table silently falls back to it.
    S.expectText = async (key, ms) => {
        if (S.locale !== "en" && !S.copy[key])
            throw new Error(`"${key}" has no ${S.locale} translation`);
        await S.waitFor(
            () => pageText().includes(S.T(key)),
            () => `the page to say "${S.T(key)}"`,
            ms,
        );
        if (S.locale !== "en" && pageText().includes(key))
            throw new Error(`the page still shows the English "${key}"`);
    };
    S.leaks = (text = pageText()) => {
        const found = [];
        for (const pattern of RAW) {
            const match = text.match(pattern);
            if (match) found.push(`${pattern} -> "${match[0]}"`);
        }
        for (const sentinel of S.sentinels)
            if (text.includes(sentinel)) found.push(`sentinel "${sentinel}"`);
        return found;
    };
    // Sampled every 40 ms for the whole phase and again at every settled screen. This is
    // a sampling check, not a guarantee: a raw detail that is on screen for less than the
    // sampling interval, between two samples, can be missed.
    let monitor;
    S.startMonitor = () => {
        clearInterval(monitor);
        monitor = setInterval(() => {
            const leaks = S.leaks();
            if (leaks.length)
                S.violations.push(
                    `screen ${S.screen()} leaked ${leaks.join("; ")} :: ${pageText().slice(0, 500)}`,
                );
        }, 40);
    };
    S.stopMonitor = () => clearInterval(monitor);
    S.assertClean = () => {
        if (S.violations.length)
            throw new Error(`screen text leaked: ${S.violations[0]}`);
    };
    const BUSY = new Set(["busy"]);
    const INFORMATIONAL = new Set(["login-unavailable", "retirement-pending"]);
    // A forward/exit control declares itself in markup (data-act). The login switch, Show logs
    // and the System Settings openers carry none, so they never count.
    S.forwardControls = (list) =>
        list.filter((c) => c.enabled && c.element.getAttribute("data-act"));
    S.invariants = (expected) => {
        S.assertClean();
        const screen = S.screen();
        if (expected && screen !== expected)
            throw new Error(`expected screen ${expected} but on ${screen}`);
        const region = S.region();
        if (!region) throw new Error("no migration screen is mounted");
        const halted =
            screen === "audio-not-ready" &&
            ["mac-restart", "retry-limit"].includes(region.dataset.waitReason);
        const logs = S.T("Show logs");
        const inRegion = S.controls(region);
        for (const row of region.querySelectorAll("[data-kind]")) {
            if (row.querySelector('[data-group="waived"]')) {
                const text = row.textContent;
                const key =
                    row.dataset.kind === "microphone"
                        ? "Allow LoopZ Engine to use the microphone to continue."
                        : "Allow LoopZ Engine to use app audio to continue.";
                if (
                    text.includes(S.T(key)) ||
                    S.controls(row).some((c) => c.name === S.T("Skip for now"))
                )
                    throw new Error(
                        "a skipped row still asks the user to allow or skip",
                    );
            }
        }
        if (
            screen !== "busy" &&
            region.querySelector('[data-status="running"]')
        )
            throw new Error("settled screen still shows an in-progress step");
        if (
            screen === "sheet-prepared" &&
            region.querySelector('[data-status="blocked"]')
        )
            throw new Error("prepared sheet retains a blocked step");
        if (
            region.querySelector(".lz-mig-progress") &&
            region.querySelector('[role="switch"], [data-kind]')
        )
            throw new Error("progress contains choices");
        if (BUSY.has(screen) || halted) {
            if (!inRegion.some((c) => c.name === logs && c.enabled))
                throw new Error(`busy screen without an enabled "${logs}"`);
        } else if (INFORMATIONAL.has(screen)) {
            // Informational banners block nothing: the workspace stays mounted.
            if (document.querySelector(".lz-migration"))
                throw new Error(
                    `banner ${screen} must not take over the workspace`,
                );
        } else if (!S.forwardControls(inRegion).length) {
            throw new Error(
                `screen ${screen} has no enabled forward/exit control: ${describe(inRegion)}`,
            );
        }
        // No usable control of the screen may stay under something else (the
        // first-run welcome card, a toast, the sticky footer) once it is scrolled
        // into view. Disabled controls ignore pointer events, so only enabled ones count.
        const covered = inRegion.filter((c) => {
            if (!c.enabled) return false;
            c.element.scrollIntoView({ block: "center" });
            const box = c.element.getBoundingClientRect();
            const x = box.left + box.width / 2;
            const y = box.top + box.height / 2;
            const hit = document.elementFromPoint(x, y);
            return !(hit && (hit === c.element || c.element.contains(hit)));
        });
        if (covered.length)
            throw new Error(
                `screen ${screen}: covered controls ${describe(covered)}`,
            );
        const leaks = S.leaks();
        if (leaks.length)
            throw new Error(`screen ${screen} leaks: ${leaks.join("; ")}`);
        // Native checks, at the end of the run, that a forward control was driven and
        // accepted on every such screen (see S.click).
        if (NEEDS_FORWARD(screen) && !halted) S.native("visit", { screen });
        return screen;
    };
    S.expectScreen = async (id, ms) => {
        await S.waitFor(() => S.screen() === id, `screen ${id}`, ms);
        // Let a transient (busy -> settled) render finish before asserting.
        await S.sleep(80);
        if (S.screen() !== id)
            await S.waitFor(() => S.screen() === id, `screen ${id}`, ms);
        S.invariants(id);
        return id;
    };
    S.shot = (name) => S.native("snapshot", { name });

    // ---- logs panel ---------------------------------------------------------------
    S.openLogs = async () => {
        await S.click(S.L("Show logs"));
        await S.waitFor(
            () => document.querySelector(".lz-log-panel .lz-log-line"),
            "log lines",
        );
    };
    S.logText = () =>
        [...document.querySelectorAll(".lz-log-panel .lz-log-line")]
            .map((line) => norm(line.textContent))
            .join("\n");
    S.expectLogs = async (needles) => {
        await S.waitFor(
            () => needles.every((needle) => S.logText().includes(needle)),
            () =>
                `log lines; missing ${JSON.stringify(needles.filter((needle) => !S.logText().includes(needle)))}; ` +
                `the log reads: ${S.logText().slice(-2500)}`,
        );
    };
    S.closeLogs = async () => {
        await S.click(S.T("Close"));
        await S.waitFor(
            () => !document.querySelector(".lz-log-panel"),
            "logs to close",
        );
    };

    // ---- flows shared by the scenarios ---------------------------------------------
    S.toPrepared = async () => {
        await S.expectScreen("sheet");
        await S.click(S.T("Continue"));
        await S.expectScreen("sheet-prepared");
    };
    S.allow = async (kind) => {
        const label =
            kind === "microphone" ? "Allow microphone" : "Allow app audio";
        await S.click(S.T(label));
        await S.expectRow(kind, "Allowed");
    };
    S.reason = (kind, key) => {
        const text = S.rowText(kind);
        if (!text.includes(S.T(key)))
            throw new Error(
                `${kind} should explain "${S.T(key)}" but reads: ${text}`,
            );
    };
    // Records the geometry of the given probes at every DOM mutation (and the screen shown
    // at that moment) so a test can prove the layout never moved while a request ran. Tops
    // are measured from the screen's heading, so scrolling the sheet is not a layout move.
    S.watchLayout = (probes) => {
        const samples = [];
        const round = (value) => Math.round(value * 10) / 10;
        const take = () => {
            const origin =
                document.getElementById("lz-mig-title")?.getBoundingClientRect()
                    .top ?? 0;
            samples.push({
                screen: S.screen(),
                boxes: probes.map((probe) => {
                    const rect = probe()?.getBoundingClientRect();
                    return rect
                        ? `${round(rect.top - origin)}+${round(rect.height)}`
                        : "gone";
                }),
            });
        };
        const observer = new MutationObserver(take);
        observer.observe(document.body, {
            subtree: true,
            childList: true,
            attributes: true,
            characterData: true,
        });
        take();
        return {
            stop: () => {
                observer.disconnect();
                take();
                return samples;
            },
        };
    };
    S.noReason = (kind) => {
        for (const key of [
            "LoopZ could not reach LoopZ Engine.",
            "The request timed out before macOS answered.",
            "LoopZ could not confirm the answer.",
        ])
            if (S.rowText(kind).includes(S.T(key)))
                throw new Error(
                    `${kind} still shows a stale reason: ${S.rowText(kind)}`,
                );
    };
    S.expectNotice = (key) => {
        if (!S.regionText().includes(S.T(key)))
            throw new Error(
                `screen ${S.screen()} should say "${S.T(key)}": ${S.regionText()}`,
            );
    };
    S.expectUpdate = async (enabled) => {
        await S.waitFor(
            () => S.isEnabled(S.T("Update LoopZ")) === enabled,
            `Update LoopZ to be ${enabled ? "enabled" : "disabled"}`,
        );
    };
    S.expectCalls = (facts, expected, field = "consentCalls") => {
        if (JSON.stringify(facts[field]) !== JSON.stringify(expected))
            throw new Error(
                `${field}: expected ${JSON.stringify(expected)} but saw ${JSON.stringify(facts[field])}`,
            );
    };
})();
