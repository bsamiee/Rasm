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
    const onKeyUp = (event: KeyboardEvent): void => {
        if (event.key === 'Alt') {
            event.preventDefault();
        }
        if (!event.altKey && !event.ctrlKey && !event.metaKey) {
            controller.abort();
            browser.runtime.sendMessage({ _tag: 'SubframeRelease', key }).catch(() => undefined);
        }
    };
    const onMessage = (message: unknown): void => {
        if (typeof message === 'object' && message !== null && '_tag' in message && message._tag === 'Close' && 'key' in message && message.key === key) {
            controller.abort();
        }
    };
    globalThis.addEventListener('keyup', onKeyUp, { capture: true, signal: controller.signal });
    browser.runtime.onMessage.addListener(onMessage);
    controller.signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(onMessage), { once: true });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { release };
