import { onModifierRelease } from '@rasm/web-interaction/keyboard/modifier-release';
import type { Message } from '#/message';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var modifierRelease: AbortController | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const observeModifierRelease = (key: string): void => {
    globalThis.modifierRelease?.abort();
    const release = (active: AbortController): void => {
        active.abort();
        browser.runtime.sendMessage<typeof Message.FromFrames.Type>({ released: key }).catch(() => undefined);
    };
    const controller = onModifierRelease(globalThis.window, release, (event) => event.key === 'Alt');
    const onMessage = ({ closed }: Partial<typeof Message.ToFrames.Type>): void => (closed === key ? controller.abort() : undefined);
    globalThis.modifierRelease = controller;
    browser.runtime.onMessage.addListener(onMessage);
    controller.signal.addEventListener(
        'abort',
        () => {
            browser.runtime.onMessage.removeListener(onMessage);
            globalThis.modifierRelease = undefined;
        },
        { once: true },
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { observeModifierRelease };
