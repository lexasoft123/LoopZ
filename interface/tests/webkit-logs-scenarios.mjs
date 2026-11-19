// App logs panel in the real WKWebView. The native replies come from the
// product's log operations (app_log_bridge.mm) over a private temporary log.
const helpers = `
const checks = [];
const check = (condition, description) => { if (!condition) throw new Error(description + " :: " + JSON.stringify({checks, body: document.body.innerText.slice(0, 1500)})); checks.push(description); };
const until = async predicate => {
    const end = performance.now() + 10000;
    while (!await predicate()) {
        if (performance.now() > end) throw new Error(JSON.stringify({checks, body: document.body.innerText.slice(0, 1800)}));
        await new Promise(resolve => setTimeout(resolve, 20));
    }
};
const bridge = request => window.webkit.messageHandlers.loopz.postMessage({version: 1, ...request});
const button = name => [...document.querySelectorAll("button")].find(item => item.textContent.trim() === name);
const rows = () => [...document.querySelectorAll(".lz-log-line")];
const rowText = row => [...row.children].map(item => item.textContent).join(" ");
// The offscreen fixture window pauses CSS animation, which would leave the
// modal's fade-in at opacity 0 in the snapshot.
const still = document.createElement("style");
still.textContent = "*{animation:none!important;transition:none!important}";
document.head.appendChild(still);
const openLogs = async label => {
    await until(() => button("Settings") || button("Настройки"));
    (button("Settings") || button("Настройки")).click();
    await until(() => button(label));
    button(label).click();
    await until(() => rows().length >= 10);
};
`;

export const beforeLogsReload = `${helpers}
await openLogs("Open app logs");
const dialog = document.querySelector('[role="dialog"]');
check(dialog && dialog.textContent.includes("App logs"), "The App logs dialog opens from Settings");
const live = rows();
check(live.length >= 13, "The live launch rows come from the native log");
check(live.some(row => row.classList.contains("error") && rowText(row).includes("helper-unavailable")), "An error row is marked as an error and keeps the exact code");
check(live.some(row => row.classList.contains("warn")), "Warnings are marked");
check(live.some(row => rowText(row).includes("update clicked")), "UI clicks are recorded");
check(document.querySelector(".lz-log-count").textContent.trim() === live.length + " lines", "The count matches the rows");
// A live push: lines after the snapshot's cursor are appended once.
const last = (await bridge({operation: "logs.get"})).last;
const push = n => window.dispatchEvent(new CustomEvent("loopz-log", {detail: [{n, t: Date.now(), level: "info", source: "engine", line: "pushed row " + n}]}));
push(last + 1);
push(last + 1);
await until(() => rows().some(row => rowText(row).includes("pushed row " + (last + 1))));
check(rows().filter(row => rowText(row).includes("pushed row " + (last + 1))).length === 1, "A repeated push is shown once");
// Switching to a previous launch shows only that launch's rows.
const select = document.querySelector(".lz-log-session");
check(select && select.options.length === 2, "The picker offers this launch and one previous launch");
const setter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, "value").set;
setter.call(select, select.options[1].value);
select.dispatchEvent(new Event("change", {bubbles: true}));
await until(() => rows().length === 4 && rows().every(row => !rowText(row).includes("update clicked")));
check(rowText(rows()[0]).includes("LoopZ desktop launching: pid=3811"), "The previous launch's own rows are shown");
// Save returns a path from the native chooser; Copy marks success.
button("Save to file…").click();
await until(() => document.body.innerText.includes("Saved to "));
check(true, "Save reports where the file went");
return {checks};
`;

export const afterLogsReload = `${helpers}
await openLogs("Open app logs");
check(rows().some(row => row.classList.contains("error")), "After reload the panel shows the launch with colored levels");
await new Promise(resolve => setTimeout(resolve, 600));
check(document.querySelector('[role="dialog"]'), "The panel is still open for the snapshot");
return {checks};
`;

export const beforeLogsRuReload = `${helpers}
localStorage.setItem("loopz-language", "ru");
return {checks: ["Russian selected before reload"]};
`;

export const afterLogsRuReload = `${helpers}
await openLogs("Открыть журнал");
check(document.querySelector('[role="dialog"]').textContent.includes("Журнал приложения"), "The panel is localized in Russian");
check(button("Копировать всё") && button("Сохранить в файл…"), "Russian action labels");
await new Promise(resolve => setTimeout(resolve, 600));
return {checks};
`;

// The titlebar Logs button: present and usable in every window state, and the
// header still fits at narrow widths (profiles set the viewport width).
const headerHelpers = `${helpers}
const state = () => bridge({operation: "state"});
const fixture = envelope => window.webkit.messageHandlers.fixture.postMessage({operation: "replace-envelope", envelope});
const ready = () => ({checked: true, maintenanceAvailable: true, components: Object.fromEntries(["engine", "driver", "service"].map(id => [id, {state: "installed", detail: ""}]))});
const logsButton = () => document.querySelector(".lz-titlebar .lz-logs-trigger");
const fits = description => {
    const bar = document.querySelector(".lz-titlebar");
    check(bar.scrollWidth <= bar.clientWidth + 1, description + ": the titlebar does not overflow (" + bar.scrollWidth + " > " + bar.clientWidth + ")");
    for (const item of bar.querySelectorAll(".lz-title-actions button, .lz-title-actions .lang")) {
        const box = item.getBoundingClientRect();
        if (!box.width) continue;
        check(box.left >= 0 && box.right <= window.innerWidth + 0.5, description + ": " + (item.textContent.trim() || item.className) + " is inside the window");
    }
    const logs = logsButton().getBoundingClientRect();
    for (const other of bar.querySelectorAll(".lz-title-actions button")) {
        if (other === logsButton() || !other.getBoundingClientRect().width) continue;
        const box = other.getBoundingClientRect();
        check(box.right <= logs.left + 0.5 || box.left >= logs.right - 0.5, description + ": Logs does not overlap " + other.textContent.trim());
    }
};
const opensPanel = async description => {
    const button = logsButton();
    check(button && button.getClientRects().length > 0, description + ": the Logs button is visible in the titlebar");
    check(button.getAttribute("aria-label") && button.title, description + ": it has an accessible name and a tooltip");
    button.click();
    await until(() => document.querySelector('[role="dialog"] .lz-log-panel') && rows().length >= 10);
    check(true, description + ": it opens the App logs panel");
    [...document.querySelectorAll('[role="dialog"] button')].find(item => ["Close", "Закрыть"].includes(item.textContent.trim())).click();
    await until(() => !document.querySelector('[role="dialog"]'));
    await until(() => document.activeElement === button);
    check(document.activeElement === logsButton(), description + ": closing the panel returns focus to the titlebar Logs button");
};
const devicesListed = () => document.querySelectorAll(".lz-device-list > *").length;
await until(() => logsButton());
`;

export const beforeLogsHeaderReload = `${headerHelpers}
const base = await state();
await opensPanel("Normal window");
fits("Normal window");
const disconnected = structuredClone(base);
disconnected.connection = {connected: false, ready: false};
await fixture(disconnected);
await until(() => document.body.innerText.includes("Connecting to LoopZ"));
check(document.body.innerText.includes("Connecting to LoopZ"), "Engine unreachable is actually rendered (Connecting banner)");
await opensPanel("Engine unreachable");
const setup = structuredClone(base);
setup.installation = ready();
setup.installation.components.engine = {state: "missing", detail: "Install the matching LoopZ Engine apps."};
setup.connection = {connected: false, ready: false};
await fixture(setup);
await until(() => document.body.innerText.includes("Finish LoopZ setup"));
await opensPanel("Setup view (components missing)");
fits("Setup view");
const none = structuredClone(base);
none.snapshot.document.devices = [];
await fixture(none);
await until(() => devicesListed() === 0);
check(devicesListed() === 0 && !document.body.innerText.includes("Connecting to LoopZ"), "No-devices state is actually rendered (empty device list, engine connected)");
await opensPanel("No devices");
await fixture(base);
await until(() => devicesListed() > 0);
return {checks};
`;

export const afterLogsHeaderReload = `${headerHelpers}
fits("After reload");
await opensPanel("After reload");
await new Promise(resolve => setTimeout(resolve, 600));
check(logsButton(), "The header is shown for the snapshot");
return {checks};
`;

export const beforeLogsHeaderRuReload = `${helpers}
localStorage.setItem("loopz-language", "ru");
return {checks: ["Russian selected before reload"]};
`;
