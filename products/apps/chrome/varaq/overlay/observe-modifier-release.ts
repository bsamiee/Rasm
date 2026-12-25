// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var modifierRelease: AbortController | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const observeModifierRelease = (key: string): void => {
    globalThis.modifierRelease?.abort();
    const observing = new AbortController();
    const { signal } = observing;
    globalThis.modifierRelease = observing;
    const onMessage = (message: unknown): void => (typeof message === 'object' && message !== null && 'closed' in message && message.closed === key ? observing.abort() : undefined);
    const onInput = (event: KeyboardEvent | PointerEvent): void => {
        (event instanceof KeyboardEvent && event.key === 'Alt' ? event : undefined)?.preventDefault();
        const rested = event instanceof PointerEvent && event.movementX === 0 && event.movementY === 0;
        (event.altKey || event.ctrlKey || event.metaKey || rested ? undefined : release)?.();
    };
    const release = (): void => {
        observing.abort();
        browser.runtime.sendMessage({ released: key }).catch(() => undefined);
    };
    globalThis.addEventListener('keyup', onInput, { capture: true, signal });
    globalThis.addEventListener('pointermove', onInput, { capture: true, signal });
    browser.runtime.onMessage.addListener(onMessage);
    signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(onMessage), { once: true });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { observeModifierRelease };
