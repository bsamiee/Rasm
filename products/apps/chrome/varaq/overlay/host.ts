import type { Message } from '#/message';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GUARD = Symbol.for('@rasm/varaq/host');
const TAG = 'varaq-switcher';
const END_EVENTS = ['toggle', 'transitionend', 'transitioncancel', 'animationcancel'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const deepActive = (root: DocumentOrShadowRoot): Element | null => {
    const el = root.activeElement;
    const shadow = el instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(el) : null;
    return shadow === null ? el : (deepActive(shadow) ?? el);
};

const mountHost = (port: chrome.runtime.Port, open: typeof Message.HostIn.cases.Open.Type, doc: HTMLDocument) => {
    const emit = (_tag: (typeof Message.HostOut.Type)['_tag']): void => port.postMessage({ _tag, key: open.key });
    const mk = <K extends keyof HTMLElementTagNameMap>(tag: K): HTMLElementTagNameMap[K] => doc.createElement(tag);
    const ac = () => new AbortController();
    doc.querySelector(TAG)?.remove();
    const host = doc.createElement(TAG);
    const surface = mk('div');
    const frame = mk('iframe');
    const sheet = new CSSStyleSheet();
    const applyCss = (text: string): void => sheet.replaceSync(text);
    const input = ac();
    const end = ac();
    const endOpts = { signal: end.signal };
    const inOpts = { capture: true, signal: input.signal };
    const prior = deepActive(doc);
    const isOpen = () => surface.matches(':popover-open');
    const finish = (): void => {
        host.remove();
        end.abort();
    };
    const on = <K extends keyof HTMLElementEventMap>(type: K, fn: (e: HTMLElementEventMap[K]) => void, opts: AddEventListenerOptions = endOpts): void => surface.addEventListener(type, fn, opts);
    applyCss(open.css);
    surface.popover = 'manual';
    surface.inert = !open.reveal;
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
    on('beforetoggle', (e) => {
        if (e.newState === 'closed' && doc.activeElement === host) {
            focus();
            if (prior instanceof HTMLElement || prior instanceof SVGElement) {
                prior.focus({ preventScroll: true });
            }
        }
    });
    END_EVENTS.forEach((type) =>
        on(type, () => {
            if (!isOpen() && (doc.hidden || surface.getAnimations().length < 1)) {
                finish();
            }
        }),
    );
    on(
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
    surface.togglePopover(open.reveal);
    frame.focus();
    emit('Mounted');
    return {
        Close: (): void => {
            input.abort();
            const visible = isOpen();
            if (visible) {
                surface.hidePopover();
            }
            if (!visible) {
                finish();
            }
        },
        Reveal: () => {
            surface.inert = false;
            surface.togglePopover(true);
            frame.focus();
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
