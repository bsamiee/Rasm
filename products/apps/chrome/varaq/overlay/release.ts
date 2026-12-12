// --- [OPERATIONS] ----------------------------------------------------------------------

const release = (key: string): void => {
    if (globalThis.top === globalThis.self) {
        return;
    }
    const guard = Symbol.for('@rasm/varaq/release');
    const previous: unknown = Reflect.get(globalThis, guard);
    if (previous instanceof AbortController) {
        previous.abort();
    }
    const controller = new AbortController();
    Reflect.set(globalThis, guard, controller);
    const onMessage = (msg: unknown): void => {
        if (typeof msg === 'object' && msg !== null && '_tag' in msg && msg._tag === 'Close' && 'key' in msg && msg.key === key) {
            controller.abort();
        }
    };
    const onKeyUp = (e: KeyboardEvent): void => {
        if (e.key === 'Alt') {
            e.preventDefault();
        }
        if (!e.altKey && !e.ctrlKey && !e.metaKey) {
            controller.abort();
            browser.runtime.sendMessage({ _tag: 'SubframeRelease', key }).catch(() => undefined);
        }
    };
    globalThis.addEventListener('keyup', onKeyUp, { capture: true, signal: controller.signal });
    browser.runtime.onMessage.addListener(onMessage);
    controller.signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(onMessage), { once: true });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { release };
