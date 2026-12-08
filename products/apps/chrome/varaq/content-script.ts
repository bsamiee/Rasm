import { Overlay } from '@rasm/web-ui/overlay';
import { WebExtension } from '@rasm/web-ui/web-extension';
import type { Message } from '#/message';
import stylesheet from '#/overlay.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = (key: string, held: boolean, zoom: number): Promise<void> | undefined => {
    const top = globalThis.top === globalThis.self;
    if (!document.hasFocus() || (top && browser.runtime.onMessage.hasListeners())) {
        return undefined;
    }
    const closing = new AbortController();
    const released = (event: KeyboardEvent): void => {
        if (event.key === 'Alt') {
            event.preventDefault();
        }
        if (!(event.altKey || event.ctrlKey || event.metaKey)) {
            removeEventListener('keyup', released, true);
            browser.runtime.sendMessage<Message>({ _tag: 'Released', key }).catch(reportError);
        }
    };
    const closed = (message: Message): void => {
        if (message._tag === 'Close' && message.key === key) {
            closing.abort();
        }
    };
    if (held) {
        addEventListener('keyup', released, { capture: true, signal: closing.signal });
    }
    browser.runtime.onMessage.addListener(closed);
    closing.signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(closed));
    if (!top) {
        return undefined;
    }
    const panel = Overlay.open({ tag: 'varaq-switcher', surface: 'div', mode: 'closed', css: stylesheet, host: WebExtension.host(zoom) });
    const frame = document.createElement('iframe');
    const loaded = Promise.withResolvers<void>();
    const end = (): void => {
        closing.abort();
        browser.runtime.sendMessage<Message>({ _tag: 'Close', key }).catch(reportError);
    };
    const observer = new MutationObserver(() => {
        if (!frame.isConnected) {
            end();
        }
    });
    const shown = (message: Message): void => {
        if (message._tag !== 'Show' || message.key !== key) {
            return;
        }
        if (!document.hasFocus()) {
            end();
            return;
        }
        panel.style.setProperty('--seed', message.seed);
        panel.style.setProperty('--count', `${message.count}`);
        if (panel.inert) {
            panel.inert = false;
            frame.focus();
        }
    };
    Object.assign(frame, { src: browser.runtime.getURL(`switcher/switcher.html#${key}`), title: browser.i18n.getMessage('switcher'), allow: 'keyboard-map', onload: () => loaded.resolve() } satisfies Partial<HTMLIFrameElement>);
    browser.runtime.onMessage.addListener(shown);
    closing.signal.addEventListener('abort', () => {
        browser.runtime.onMessage.removeListener(shown);
        observer.disconnect();
        Overlay.close(panel);
        loaded.resolve();
    });
    panel.inert = true;
    panel.replaceChildren(frame);
    [document, document.documentElement].forEach((parent) => observer.observe(parent, { childList: true }));
    return loaded.promise;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { open };
