import type { Message } from '#/message';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var modifierRelease: AbortController | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const observeModifierRelease = (key: string): void => {
    globalThis.modifierRelease?.abort();
    const controller = new AbortController();
    const { signal } = controller;
    globalThis.modifierRelease = controller;
    const onMessage = ({ closed }: Partial<typeof Message.ToFrames.Type>): void => (closed === key ? controller.abort() : undefined);
    const onInput = (event: KeyboardEvent | PointerEvent): void => {
        (event instanceof KeyboardEvent && event.key === 'Alt' ? event : undefined)?.preventDefault();
        const isAtRest = event instanceof PointerEvent && event.movementX === 0 && event.movementY === 0;
        (event.altKey || event.ctrlKey || event.metaKey || isAtRest ? undefined : release)?.();
    };
    const release = (): void => {
        controller.abort();
        browser.runtime.sendMessage<typeof Message.FromFrames.Type>({ released: key }).catch(() => undefined);
    };
    globalThis.addEventListener('keyup', onInput, { capture: true, signal });
    globalThis.addEventListener('pointermove', onInput, { capture: true, signal });
    browser.runtime.onMessage.addListener(onMessage);
    signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(onMessage), { once: true });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { observeModifierRelease };
