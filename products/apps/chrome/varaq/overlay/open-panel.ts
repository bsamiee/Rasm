import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Option } from 'effect';
import type { Message } from '#/message';
import { observeModifierRelease } from '#/overlay/observe-modifier-release';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openPanel = ({ key, css, zoom, isRevealed, ...source }: { readonly key: string; readonly css: string; readonly zoom: number; readonly isRevealed: boolean } & Pick<HTMLIFrameElement, 'src' | 'title'>) => {
    const { activeElement } = document;
    return (document.hasFocus() ? ExtensionOverlay.open({ tag: 'varaq-switcher', popover: 'div', css, zoom, deferred: !isRevealed }) : Option.none()).pipe(
        Option.map((overlay) => {
            const { popover } = overlay;
            const listeners = new AbortController();
            const frame = Object.assign(document.createElement('iframe'), { ...source, allow: 'keyboard-map; clipboard-write' });
            const port = browser.runtime.connect({ name: key });
            const reveal = () => {
                overlay.reveal();
                frame.contentWindow?.focus();
            };
            const close = () => {
                listeners.abort();
                port.disconnect();
                (frame.isConnected ? overlay : undefined)?.close();
            };
            port.onDisconnect.addListener(close);
            port.onMessage.addListener((message: typeof Message.ToContentScript.Type) => (message._tag === 'Reveal' ? reveal() : popover.style.setProperty('--panel-block-size', `${message.blockSize}px`)));
            popover.addEventListener('pointerdown', ({ target }) => (target === popover ? close() : undefined), { capture: true, signal: listeners.signal });
            popover.replaceChildren(frame);
            (isRevealed ? frame : undefined)?.focus();
            observeModifierRelease(key);
            return { isFocusNested: activeElement instanceof HTMLIFrameElement || (activeElement instanceof HTMLElement && browser.dom.openOrClosedShadowRoot(activeElement) !== null) };
        }),
        Option.getOrUndefined,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { openPanel };
