import test from "node:test";
import assert from "node:assert/strict";
import {
    withWatchdog,
    identityRequestGate,
    startIdentityStatusProbes,
} from "../src/migration-request.js";

test("browser timers are called with their global receiver semantics", async () => {
    const interval = globalThis.setInterval,
        clear = globalThis.clearInterval;
    try {
        globalThis.setInterval = function () {
            assert.equal(this, undefined);
            return 7;
        };
        globalThis.clearInterval = function (id) {
            assert.equal(this, undefined);
            assert.equal(id, 7);
        };
        assert.deepEqual(
            await withWatchdog(
                () => Promise.resolve({ state: "complete" }),
                { request: { action: "continue" } },
                () => false,
            ),
            { state: "complete" },
        );
    } finally {
        globalThis.setInterval = interval;
        globalThis.clearInterval = clear;
    }
});

for (const [action, cap] of [
    ["status", 10000],
    ["continue", 170000],
    ["recover", 170000],
    ["ask", 70000],
]) {
    test(`${action} display cap retains ownership and never duplicates an outstanding request`, async () => {
        let now = 0,
            tick,
            cleared = 0,
            calls = 0,
            finish;
        const clock = {
            now: () => now,
            setInterval: (fn) => {
                tick = fn;
                return 1;
            },
            clearInterval: () => {
                cleared++;
            },
        };
        const gate = identityRequestGate(() => {
            calls++;
            return new Promise((resolve) => {
                finish = resolve;
            });
        });
        let settled = false;
        const request = withWatchdog(
            gate.send,
            { request: { action } },
            () => true,
            clock,
        ).then((r) => {
            settled = true;
            return r;
        });
        await Promise.resolve();
        await Promise.resolve();
        now = cap - 1;
        tick();
        await Promise.resolve();
        assert.equal(settled, false);
        now = cap;
        tick();
        assert.deepEqual(await request, { stillWorking: true });
        assert.equal(cleared, 1);
        assert.equal(gate.busy, true);
        assert.deepEqual(await gate.send({ request: { action } }), {
            stillWorking: true,
        });
        assert.equal(calls, 1);
        finish({ state: "awaiting-choices" });
        for (let i = 0; i < 5; i++) await Promise.resolve();
        assert.equal(gate.busy, false);
    });
}
test("an idle lost response fails at ten seconds without resending", async () => {
    let now = 0,
        tick,
        calls = 0;
    const clock = {
        now: () => now,
        setInterval: (fn) => {
            tick = fn;
            return 1;
        },
        clearInterval: () => {},
    };
    const gate = identityRequestGate(() => {
        calls++;
        return new Promise(() => {});
    });
    const result = withWatchdog(
        gate.send,
        { request: { action: "ask" } },
        () => false,
        clock,
    );
    await Promise.resolve();
    await Promise.resolve();
    now = 10000;
    tick();
    await assert.rejects(result, /timed out/);
    assert.equal(calls, 1);
    assert.equal(gate.busy, true);
});

test("a lost promise unlocks only after ten seconds of positive native idle, and late settlement cannot unlock a newer request", async () => {
    let now = 0,
        calls = 0,
        releases = 0;
    const finish = [];
    const gate = identityRequestGate(
        () => {
            calls++;
            return new Promise((resolve) => finish.push(resolve));
        },
        () => releases++,
        { now: () => now },
    );
    const old = gate.send({ request: { action: "continue" } });
    await Promise.resolve();
    await Promise.resolve();
    gate.markDisplayCap();
    gate.observeNative({ state: "migrating", busy: true });
    now = 30000;
    gate.observeNative({ state: "migrating", busy: true });
    assert.equal(gate.busy, true);
    gate.observeNative({ state: "idle" }); // missing busy=false is not proof
    now = 50000;
    gate.observeNative(null);
    assert.equal(gate.busy, true);
    gate.observeNative({ state: "awaiting-choices", busy: false });
    now = 59999;
    gate.observeNative({ state: "awaiting-choices", busy: false });
    assert.equal(gate.busy, true);
    now = 60000;
    gate.observeNative({ state: "awaiting-choices", busy: false });
    assert.equal(gate.busy, false);
    assert.equal(releases, 1);
    const current = gate.send({ request: { action: "continue" } });
    await Promise.resolve();
    await Promise.resolve();
    assert.equal(calls, 2);
    finish[0]({ state: "complete" });
    await old;
    assert.equal(gate.busy, true);
    assert.equal(releases, 1);
    finish[1]({ state: "complete" });
    await current;
    assert.equal(gate.busy, false);
    assert.equal(releases, 2);
});

test("native busy interrupts the idle release window", async () => {
    let now = 0;
    const gate = identityRequestGate(
        () => new Promise(() => {}),
        () => {},
        { now: () => now },
    );
    gate.send({});
    gate.markDisplayCap();
    gate.observeNative({ state: "idle", busy: false });
    now = 9000;
    gate.observeNative({ state: "migrating", busy: true });
    now = 10000;
    gate.observeNative({ state: "idle", busy: false });
    now = 19000;
    gate.observeNative({ state: "idle", busy: false });
    assert.equal(gate.busy, true);
    now = 20000;
    gate.observeNative({ state: "idle", busy: false });
    assert.equal(gate.busy, false);
});

test("the actual status-probe effect owns its 1s timer, one probe, and cleanup", async () => {
    let now = 0,
        tick,
        cleared = 0,
        probes = 0,
        settle;
    const gate = identityRequestGate(
        () => new Promise(() => {}),
        () => {},
        { now: () => now },
    );
    gate.send({ request: { action: "continue" } });
    const observed = [];
    const observe = gate.observeNative;
    gate.observeNative = (snapshot) => {
        observed.push(snapshot);
        observe(snapshot);
    };
    const stop = startIdentityStatusProbes(
        gate,
        (message) => {
            assert.deepEqual(message, {
                version: 1,
                operation: "identity-migration",
                request: { action: "status" },
            });
            probes++;
            return new Promise((resolve, reject) => {
                settle = { resolve, reject };
            });
        },
        {
            setInterval: (callback, delay) => {
                assert.equal(delay, 1000);
                tick = callback;
                return 7;
            },
            clearInterval: (id) => {
                assert.equal(id, 7);
                cleared++;
            },
        },
    );
    await tick();
    assert.equal(probes, 0);
    gate.markDisplayCap();
    const first = tick();
    await tick();
    assert.equal(probes, 1);
    settle.resolve({ state: "migrating", busy: true });
    await first;
    assert.equal(gate.busy, true);
    const failed = tick();
    settle.reject(new Error("missing status"));
    await failed;
    assert.equal(observed.at(-1), null);
    const idle = tick();
    settle.resolve({ state: "idle", busy: false });
    await idle;
    now = 10000;
    const released = tick();
    settle.resolve({ state: "idle", busy: false });
    await released;
    assert.equal(gate.busy, false);
    await tick();
    assert.equal(probes, 4);
    stop();
    assert.equal(cleared, 1);
    await tick();
    assert.equal(probes, 4);
});

test("status-probe cleanup ignores an outstanding reply and never restarts", async () => {
    let tick,
        finish,
        calls = 0;
    const seen = [];
    const gate = {
        busy: true,
        displayCapped: true,
        observeNative: (value) => seen.push(value),
    };
    const stop = startIdentityStatusProbes(
        gate,
        () => {
            calls++;
            return new Promise((resolve) => {
                finish = resolve;
            });
        },
        {
            setInterval: (fn) => {
                tick = fn;
                return 1;
            },
            clearInterval: () => {},
        },
    );
    const pending = tick();
    stop();
    finish({ state: "idle", busy: false });
    await pending;
    await tick();
    assert.equal(calls, 1);
    assert.deepEqual(seen, []);
});
