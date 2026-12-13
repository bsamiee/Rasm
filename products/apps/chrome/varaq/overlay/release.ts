// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var varaqRelease: AbortController | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const release = (key: string): void => {
    globalThis.varaqRelease?.abort();
    const controller = new AbortController();
    globalThis.varaqRelease = controller;
    const onMessage = (msg: unknown): void => {
        if (typeof msg === 'object' && msg !== null && '_tag' in msg && msg._tag === 'Close' && 'key' in msg && msg.key === key) {
            controller.abort();
        }
    };
    globalThis.addEventListener(
        'keyup',
        (e) => {
            if (e.key === 'Alt') {
                e.preventDefault();
            }
            if (!e.altKey && !e.ctrlKey && !e.metaKey) {
                controller.abort();
                browser.runtime.sendMessage({ _tag: 'SubframeRelease', key }).catch(() => undefined);
            }
        },
        { capture: true, signal: controller.signal },
    );
    browser.runtime.onMessage.addListener(onMessage);
    controller.signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(onMessage), { once: true });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { release };
