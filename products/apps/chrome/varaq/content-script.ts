import { Overlay } from '@rasm/web-ui/overlay';
import type { Data } from 'effect';
import type { Message } from '#/message';
import stylesheet from '#/overlay.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const mount = (key: string, closing: AbortController, frame: HTMLIFrameElement) => {
    const panel = Overlay.open({ tag: 'varaq-switcher', surface: 'div', mode: 'closed', css: stylesheet, host: Overlay.webExtension });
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
    Object.assign(frame, { src: browser.runtime.getURL(`switcher/switcher.html#${key}`), title: browser.i18n.getMessage('switcher'), allow: 'keyboard-map', onload: () => loaded.resolve() } satisfies Partial<HTMLIFrameElement>);
    closing.signal.addEventListener('abort', () => {
        observer.disconnect();
        panel.hidePopover();
        loaded.resolve();
    });
    panel.inert = true;
    panel.replaceChildren(frame);
    [document, document.documentElement].forEach((parent) => observer.observe(parent, { childList: true }));
    return {
        loaded: loaded.promise,
        show: ({ zoom, seed, count }: Data.TaggedEnum.Value<Message, 'Show'>): void => {
            if (!document.hasFocus()) {
                end();
                return;
            }
            panel.style.setProperty('--page-zoom', `${zoom}`);
            panel.style.setProperty('--seed', seed);
            panel.style.setProperty('--count', `${count}`);
            if (panel.inert) {
                panel.inert = false;
                frame.focus();
            }
        },
    };
};

const open = (key: string, held: boolean): Promise<void> | undefined => {
    const top = globalThis.top === globalThis.self;
    if (!document.hasFocus() || (top && browser.runtime.onMessage.hasListeners())) {
        return undefined;
    }
    const closing = new AbortController();
    const frame = top ? document.createElement('iframe') : undefined;
    const panel = frame instanceof HTMLIFrameElement ? mount(key, closing, frame) : undefined;
    const released = (event: KeyboardEvent): void => {
        if (event.key === 'Alt') {
            event.preventDefault();
        }
        if (!(event.altKey || event.ctrlKey || event.metaKey)) {
            removeEventListener('keyup', released, true);
            browser.runtime.sendMessage<Message>({ _tag: 'Released', key }).catch(reportError);
        }
    };
    const received = (message: Message): void => {
        if (message._tag === 'Close' && message.key === key) {
            closing.abort();
        }
        if (message._tag === 'Show' && message.key === key) {
            panel?.show(message);
        }
    };
    if (held) {
        addEventListener('keyup', released, { capture: true, signal: closing.signal });
    }
    browser.runtime.onMessage.addListener(received);
    closing.signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(received));
    return panel?.loaded;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { open };
