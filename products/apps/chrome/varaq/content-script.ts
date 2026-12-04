import { Overlay } from '@rasm/web-overlay';
import type { Data } from 'effect';
import type { Message } from '#/message';
import stylesheet from '#/overlay.css?inline';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAG = 'varaq-switcher';

// --- [OPERATIONS] ----------------------------------------------------------------------

const mount = (key: string, closing: AbortController) => {
    const loaded = Promise.withResolvers<void>();
    const panel = Overlay.open({ tag: TAG, surface: 'div', mode: 'closed', css: stylesheet });
    const frame = Object.assign(document.createElement('iframe'), {
        src: Object.assign(new URL(browser.runtime.getURL('switcher/switcher.html')), { hash: key }).href,
        title: browser.i18n.getMessage('switcher'),
        allow: 'keyboard-map',
        onload: () => loaded.resolve(),
    } satisfies Partial<HTMLIFrameElement>);
    const observer = new MutationObserver(() => {
        if (!frame.isConnected) {
            closing.abort();
        }
    });
    closing.signal.addEventListener('abort', () => {
        observer.disconnect();
        loaded.resolve();
        if (frame.isConnected) {
            panel.hidePopover();
        }
    });
    panel.inert = true;
    panel.replaceChildren(frame);
    [document, document.documentElement, panel].forEach((parent) => observer.observe(parent, { childList: true }));
    return {
        loaded: loaded.promise,
        show: ({ zoom, seed, count }: Data.TaggedEnum.Value<Message, 'Show'>): void => {
            Overlay.zoom(TAG, zoom);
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
    if (!document.hasFocus()) {
        return undefined;
    }
    const closing = new AbortController();
    const panel = globalThis.top === globalThis.self ? mount(key, closing) : undefined;
    const released = (event: KeyboardEvent): void => {
        if (event.key === 'Alt') {
            event.preventDefault();
        }
        if (!(event.altKey || event.ctrlKey || event.metaKey)) {
            removeEventListener('keyup', released, true);
            browser.runtime.sendMessage<Message>({ _tag: 'Released', key }).catch(reportError);
        }
    };
    const received = (message: Message, _sender: chrome.runtime.MessageSender, respond: (focused: boolean) => void): void => {
        if (message._tag === 'Close' && message.key === key) {
            closing.abort();
        }
        if (message._tag === 'Show' && message.key === key) {
            const focused = document.hasFocus();
            if (focused) {
                panel?.show(message);
            }
            respond(focused);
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
