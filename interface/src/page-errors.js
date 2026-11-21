// Report page failures without recursively reporting a failure of the log channel.
export function reportPageError(message) {
    try {
        const bridge = globalThis.webkit?.messageHandlers?.loopz;
        const text = String(message || "Unknown page error").slice(0, 1000);
        Promise.resolve(
            bridge?.postMessage({
                version: 1,
                operation: "logs.page",
                message: text,
            }),
        ).catch(() => {});
    } catch {
        // The logging channel itself must not cause another page error.
    }
}
