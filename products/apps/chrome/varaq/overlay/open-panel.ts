import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Option } from 'effect';
import { observeModifierRelease } from '#/overlay/observe-modifier-release';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openPanel = ({ key, css, zoom, isRevealed, ...page }: { readonly key: string; readonly css: string; readonly zoom: number; readonly isRevealed: boolean } & Pick<HTMLIFrameElement, 'src' | 'title'>) => {
    const { activeElement } = document;
    return ExtensionOverlay.open({ tag: 'varaq-switcher', popover: 'div', css, zoom, deferred: !isRevealed, frame: { ...page, allow: 'keyboard-map; clipboard-write' } }).pipe(
        Option.map((overlay) => {
            const port = browser.runtime.connect({ name: key });
            port.onDisconnect.addListener(() => overlay.close());
            overlay.signal.addEventListener('abort', () => port.disconnect(), { once: true });
            observeModifierRelease(key);
            return { isFocusNested: activeElement instanceof HTMLIFrameElement || (activeElement instanceof HTMLElement && browser.dom.openOrClosedShadowRoot(activeElement) !== null) };
        }),
        Option.getOrUndefined,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { openPanel };
