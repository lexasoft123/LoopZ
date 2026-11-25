// This gate follows the actual bridge promise, not the display watchdog. A slow
// request remains owned after the page starts saying "still working".
export function identityRequestGate(
    transport,
    onSettled = () => {},
    clock = { now: () => performance.now() },
) {
    let active = null,
        generation = 0;
    const release = (token) => {
        if (active !== token) return;
        active = null;
        onSettled();
    };
    return {
        get busy() {
            return active !== null;
        },
        get displayCapped() {
            return active?.displayCapped === true;
        },
        markDisplayCap() {
            if (active) {
                active.displayCapped = true;
                active.idleSince = null;
            }
        },
        observeNative(snapshot) {
            if (!active?.displayCapped) return;
            const idle =
                snapshot?.busy === false &&
                typeof snapshot.state === "string" &&
                !snapshot.launchRetrying &&
                ![
                    "preparing",
                    "asking-consent",
                    "migrating",
                    "retiring",
                    "rolling-back",
                ].includes(snapshot.state);
            if (!idle) {
                active.idleSince = null;
                return;
            }
            const now = clock.now();
            active.idleSince ??= now;
            if (now - active.idleSince >= 10000) release(active);
        },
        send(message) {
            if (active) return Promise.resolve({ stillWorking: true });
            const token = {
                generation: ++generation,
                displayCapped: false,
                idleSince: null,
            };
            active = token;
            return Promise.resolve()
                .then(() => transport(message))
                .finally(() => release(token));
        },
    };
}

// Read-only liveness probes own their timer and one outstanding status request.
export function startIdentityStatusProbes(
    gate,
    transport,
    clock = {
        setInterval: (callback, delay) => setInterval(callback, delay),
        clearInterval: (handle) => clearInterval(handle),
    },
) {
    let stopped = false,
        probing = false;
    const timer = clock.setInterval(async () => {
        if (stopped || probing || !gate.displayCapped || !gate.busy) return;
        probing = true;
        try {
            const reply = await transport({
                version: 1,
                operation: "identity-migration",
                request: { action: "status" },
            });
            if (!stopped) gate.observeNative(reply);
        } catch {
            if (!stopped) gate.observeNative(null);
        } finally {
            probing = false;
        }
    }, 1000);
    return () => {
        stopped = true;
        clock.clearInterval(timer);
    };
}

export async function withWatchdog(
    transport,
    message,
    isBusy,
    clock = {
        now: () => performance.now(),
        setInterval: (callback, delay) => setInterval(callback, delay),
        clearInterval: (handle) => clearInterval(handle),
    },
) {
    const action = message.request?.action;
    const cap =
        action === "ask"
            ? 70000
            : ["continue", "recover"].includes(action)
              ? 170000
              : 10000;
    const started = clock.now();
    let idleSince = started,
        everBusy = false,
        timer;
    try {
        return await Promise.race([
            Promise.resolve().then(() => transport(message)),
            new Promise((resolve, reject) => {
                timer = clock.setInterval(() => {
                    const now = clock.now(),
                        busy = isBusy();
                    if (busy) {
                        everBusy = true;
                        idleSince = now;
                    }
                    if (now - started >= cap && (busy || everBusy))
                        resolve({ stillWorking: true });
                    else if (!busy && now - idleSince >= 10000)
                        reject(new Error("identity request timed out"));
                }, 200);
            }),
        ]);
    } finally {
        clock.clearInterval(timer);
    }
}
