import { ContentUi } from '@rasm/web-extension/content-ui';
import { Shortcut } from '@rasm/web-extension/shortcut';
import { Option } from 'effect';
import { Message } from '#/message';
import stylesheet from '#/overlay/surface.css?inline';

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
        if (!Shortcut.held(event)) {
            removeEventListener('keyup', released, true);
            browser.runtime.sendMessage<Message>(Message.Released({ key })).catch(reportError);
        }
    };
    const closed = (message: Message): void => {
        if (Message.$is('Close')(message) && message.key === key) {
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
    const opened = ContentUi.open({ tag: 'varaq-switcher', surface: 'div', mode: 'closed', css: stylesheet, zoom });
    if (Option.isNone(opened)) {
        closing.abort();
        return undefined;
    }
    const { surface, signal } = opened.value;
    const frame = document.createElement('iframe');
    const loaded = Promise.withResolvers<void>();
    const end = (): void => {
        closing.abort();
        browser.runtime.sendMessage<Message>(Message.Close({ key })).catch(reportError);
    };
    const shown = (message: Message): void => {
        if (!Message.$is('Show')(message) || message.key !== key) {
            return;
        }
        if (!document.hasFocus()) {
            end();
            return;
        }
        surface.style.setProperty('--seed', message.seed);
        surface.style.setProperty('--count', `${message.count}`);
        if (surface.inert) {
            surface.inert = false;
            frame.focus();
        }
    };
    Object.assign(frame, { src: browser.runtime.getURL(`switcher/page.html#${key}`), title: browser.i18n.getMessage('switcher'), allow: 'keyboard-map', onload: () => loaded.resolve() } satisfies Partial<HTMLIFrameElement>);
    browser.runtime.onMessage.addListener(shown);
    signal.addEventListener('abort', end, { signal: closing.signal });
    closing.signal.addEventListener('abort', () => {
        browser.runtime.onMessage.removeListener(shown);
        ContentUi.close(surface);
        loaded.resolve();
    });
    surface.inert = true;
    surface.replaceChildren(frame);
    return loaded.promise;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { open };
