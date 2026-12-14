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

const mountHost = (port: chrome.runtime.Port, open: typeof Message.HostIn.cases.Open.Type, doc: HTMLDocument) => {
    const emit = (_tag: (typeof Message.HostOut.Type)['_tag']): void => port.postMessage({ _tag, key: open.key });
    const mk = <K extends keyof HTMLElementTagNameMap>(tag: K): HTMLElementTagNameMap[K] => doc.createElement(tag);
    doc.querySelector(TAG)?.remove();
    const host = doc.createElement(TAG);
    const surface = mk('div');
    const frame = mk('iframe');
    const sheet = new CSSStyleSheet();
    const applyCss = (text: string): void => sheet.replaceSync(text);
    const input = new AbortController();
    const inOpts = { capture: true, signal: input.signal };
    const prior = deepActive(doc);
    applyCss(open.css);
    surface.popover = 'manual';
    surface.inert = !open.reveal;
    frame.autofocus = open.reveal;
    surface.style.cssText = open.style;
    surface.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    frame.src = open.src;
    frame.title = open.title;
    frame.allow = 'keyboard-map';
    surface.append(frame);
    const shadow = host.attachShadow({ mode: 'closed' });
    shadow.adoptedStyleSheets = [sheet];
    shadow.append(surface);
    doc.documentElement.append(host);
    surface.addEventListener('beforetoggle', (e) => {
        if (e.newState === 'closed' && doc.activeElement === host) {
            focus();
            if (prior instanceof HTMLElement || prior instanceof SVGElement) {
                prior.focus({ preventScroll: true });
            }
        }
    });
    surface.addEventListener(
        'pointerdown',
        (e) => {
            if (e.target === surface) {
                emit('Dismissed');
            }
        },
        inOpts,
    );
    addEventListener(
        'keyup',
        (e) => {
            if (e.key === 'Alt') {
                e.preventDefault();
            }
            if (!e.altKey && !e.ctrlKey && !e.metaKey) {
                emit('Released');
            }
        },
        inOpts,
    );
    input.signal.addEventListener(
        'abort',
        () => {
            surface.togglePopover(false);
            const animations = doc.hidden || surface.inert ? [] : surface.getAnimations({ subtree: true });
            Promise.allSettled(animations.map(({ finished }) => finished))
                .then(() => host.remove())
                .catch(reportError);
        },
        { once: true },
    );
    surface.showPopover();
    emit('Mounted');
    return {
        Close: () => input.abort(),
        Reveal: () => {
            surface.inert = false;
            frame.contentWindow?.focus();
        },
        Theme: ({ css }: typeof Message.HostIn.cases.Theme.Type) => applyCss(css),
        Var: ({ name, value }: typeof Message.HostIn.cases.Var.Type) => surface.style.setProperty(name, value),
    } as const;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

if (!(GUARD in globalThis)) {
    Reflect.set(globalThis, GUARD, true);
    const mounts = new WeakMap<chrome.runtime.Port, ReturnType<typeof mountHost> | undefined>();
    browser.runtime.onConnect.addListener((port) => {
        if (port.name === 'varaq-host') {
            const close = () => mounts.get(port)?.Close();
            const route: { readonly [K in (typeof Message.HostIn.Type)['_tag']]: (message: Extract<typeof Message.HostIn.Type, { readonly _tag: K }>) => void } = {
                Open: (open): void => {
                    close();
                    const hosted = document.hasFocus() && document instanceof HTMLDocument ? mountHost(port, open, document) : undefined;
                    if (hosted === undefined) {
                        port.postMessage({ _tag: 'Blurred', key: open.key });
                        port.disconnect();
                    }
                    mounts.set(port, hosted);
                },
                Close: close,
                Reveal: () => mounts.get(port)?.Reveal(),
                Theme: (message) => mounts.get(port)?.Theme(message),
                Var: (message) => mounts.get(port)?.Var(message),
            };
            port.onMessage.addListener(<K extends (typeof Message.HostIn.Type)['_tag']>(message: Extract<typeof Message.HostIn.Type, { readonly _tag: K }>) => route[message._tag](message));
            port.onDisconnect.addListener(close);
        }
    });
}
