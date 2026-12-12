import type { Message } from '#/message';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GUARD = Symbol.for('@rasm/varaq/host');
const TAG = 'varaq-switcher';

// --- [OPERATIONS] ----------------------------------------------------------------------

const deepActive = (root: DocumentOrShadowRoot): Element | null => {
    const el = root.activeElement;
    const shadow = el instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(el) : null;
    return shadow === null ? el : (deepActive(shadow) ?? el);
};

const when = (ok: boolean, fn: () => void): void => {
    if (ok) {
        fn();
    }
};

const mountHost = (port: chrome.runtime.Port, { key, src, title, style, css, reveal }: typeof Message.HostIn.cases.Open.Type, doc: Document = document) => {
    const emit = (_tag: (typeof Message.HostOut.Type)['_tag']): void => port.postMessage({ _tag, key });
    if (!doc.hasFocus() || !(doc instanceof HTMLDocument)) {
        emit('Blurred');
        port.disconnect();
        return;
    }
    const mk = (tag: string) => doc.createElement(tag);
    doc.querySelector(TAG)?.remove();
    const host = mk(TAG);
    const surface = mk('div');
    const frame = mk('iframe');
    const sheet = new CSSStyleSheet();
    const input = new AbortController();
    const end = new AbortController();
    const endOpts = { signal: end.signal };
    const inOpts = { capture: true, signal: input.signal };
    const prior = deepActive(doc);
    const isOpen = () => surface.matches(':popover-open');
    const show = (): void => {
        surface.inert = false;
        surface.togglePopover(true);
        frame.focus();
    };
    const finish = (): void => {
        host.remove();
        end.abort();
    };
    const on = <K extends keyof HTMLElementEventMap>(type: K, fn: (e: HTMLElementEventMap[K]) => void, opts: AddEventListenerOptions = endOpts): void => surface.addEventListener(type, fn, opts);
    sheet.replaceSync(css);
    host.style.cssText = 'all:initial!important';
    surface.popover = 'manual';
    surface.inert = !reveal;
    surface.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    surface.style.cssText = style;
    Object.assign(frame, { src, title, allow: 'keyboard-map' });
    surface.append(frame);
    const shadow = host.attachShadow({ mode: 'closed' });
    shadow.adoptedStyleSheets = [sheet];
    shadow.append(surface);
    doc.documentElement.append(host);
    const onEnd = (): void => when(!isOpen() && (doc.hidden || surface.getAnimations().length === 0), finish);
    if (prior instanceof HTMLElement) {
        on('beforetoggle', ({ newState }) => when(newState === 'closed' && doc.activeElement === host, () => prior.focus({ preventScroll: true })));
    }
    on('toggle', onEnd);
    on('transitionend', onEnd);
    on('pointerdown', ({ target }) => when(target === surface, () => emit('Dismissed')), inOpts);
    globalThis.addEventListener(
        'keyup',
        (e) => {
            when(e.key === 'Alt', () => e.preventDefault());
            when(!e.altKey && !e.ctrlKey && !e.metaKey, () => emit('Released'));
        },
        inOpts,
    );
    when(reveal, show);
    emit('Mounted');
    return (next?: Exclude<typeof Message.HostIn.Type, { readonly _tag: 'Open' }>): void => {
        if (next === undefined || next._tag === 'Close') {
            input.abort();
            (isOpen() ? () => surface.hidePopover() : finish)();
            return;
        }
        when(next._tag === 'Reveal' && next.key === key, show);
        if (next._tag === 'Theme') {
            sheet.replaceSync(next.css);
        }
        if (next._tag === 'Var') {
            surface.style.setProperty(next.name, next.value);
        }
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

if (!(GUARD in globalThis)) {
    Reflect.set(globalThis, GUARD, true);
    browser.runtime.onConnect.addListener((port) => {
        if (port.name !== 'varaq-host') {
            return;
        }
        const slot: [ReturnType<typeof mountHost>] = [undefined];
        port.onMessage.addListener((message: typeof Message.HostIn.Type) => {
            if (message._tag !== 'Open') {
                slot[0]?.(message);
                return;
            }
            slot[0]?.();
            slot[0] = mountHost(port, message);
        });
        port.onDisconnect.addListener(() => slot[0]?.());
    });
}
