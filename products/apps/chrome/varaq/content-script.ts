import { Overlay } from '@rasm/web-overlay';
import type { Released } from '#/messages';
import stylesheet from '#/overlay.css?inline';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface Window {
        [WATCH]?: { readonly key: string; readonly controller: AbortController };
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAG = 'varaq-switcher';
const WATCH = Symbol.for('varaq/watch');

// --- [OPERATIONS] ----------------------------------------------------------------------

const watch = (key: string): void => {
    window[WATCH]?.controller.abort();
    if (document.hasFocus()) {
        const controller = new AbortController();
        window[WATCH] = { key, controller };
        globalThis.addEventListener(
            'keyup',
            ({ altKey, ctrlKey, metaKey }) => {
                if (!(altKey || ctrlKey || metaKey)) {
                    controller.abort();
                    browser.runtime.sendMessage({ _tag: 'Released', key } satisfies typeof Released.Type).catch(() => undefined);
                }
            },
            { capture: true, signal: controller.signal },
        );
    }
};

const mount = (key: string, factor: number): Promise<void> => {
    if (!document.hasFocus()) {
        return Promise.resolve();
    }
    const { promise, resolve } = Promise.withResolvers<void>();
    const opened = Overlay.open({ tag: TAG, surface: 'div', mode: 'closed', css: stylesheet, lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir'), zoom: factor });
    const observer = new MutationObserver(() => {
        if (!opened.isConnected) {
            resolve();
        }
    });
    const frame = Object.assign(document.createElement('iframe'), {
        src: Object.assign(new URL(browser.runtime.getURL('switcher/switcher.html')), { hash: key }).href,
        title: browser.i18n.getMessage('switcher'),
        allow: 'keyboard-map',
        onload: () => resolve(),
    } satisfies Partial<HTMLIFrameElement>);
    Object.assign(opened.dataset, { key, state: 'pending' });
    opened.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    opened.addEventListener('toggle', ({ newState }) => {
        if (newState === 'closed') {
            resolve();
        }
    });
    [document, document.documentElement].forEach((parent) => observer.observe(parent, { childList: true }));
    opened.replaceChildren(frame);
    return promise.finally(() => observer.disconnect());
};

const surface = (key: string): HTMLElement | undefined => {
    const opened = Overlay.surface(TAG);
    return opened?.dataset['key'] === key ? opened : undefined;
};

const reveal = (key: string, seed: string, width: number): boolean => {
    const focused = document.hasFocus();
    const opened = focused ? surface(key) : undefined;
    opened?.style.setProperty('--seed', seed);
    opened?.style.setProperty('--tray', CSS.px(width).toString());
    if (opened?.dataset['state'] === 'pending') {
        opened.dataset['state'] = 'shown';
        opened.querySelector('iframe')?.focus();
    }
    return focused;
};

const zoom = (key: string, factor: number): void => {
    if (surface(key) !== undefined) {
        Overlay.zoom(TAG, factor);
    }
};

const unmount = (key: string, kept: boolean): void => {
    const watched = window[WATCH];
    if (watched?.key === key) {
        watched.controller.abort();
    }
    if (surface(key) !== undefined) {
        (kept ? Overlay.close : Overlay.remove)(TAG);
    }
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount, reveal, unmount, watch, zoom };
