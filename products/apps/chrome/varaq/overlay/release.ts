// --- [VALUES] --------------------------------------------------------------------------

const message = { close: 'Close', released: 'SubframeRelease' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var varaqRelease: AbortController | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const listen = (signal: AbortSignal, notify: () => void): void =>
    globalThis.addEventListener(
        'keyup',
        (event) => {
            (event.key === 'Alt' ? event : undefined)?.preventDefault();
            (event.altKey || event.ctrlKey || event.metaKey ? undefined : notify)?.();
        },
        { capture: true, signal },
    );

const release = Object.assign(
    (key: string): void => {
        globalThis.varaqRelease?.abort();
        const controller = new AbortController();
        globalThis.varaqRelease = controller;
        const onMessage = (wire: unknown): void => (typeof wire === 'object' && wire !== null && '_tag' in wire && wire._tag === message.close && 'key' in wire && wire.key === key ? controller.abort() : undefined);
        listen(controller.signal, () => {
            controller.abort();
            browser.runtime.sendMessage({ _tag: message.released, key }).catch(() => undefined);
        });
        browser.runtime.onMessage.addListener(onMessage);
        controller.signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(onMessage), { once: true });
    },
    { listen, message },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { release };
