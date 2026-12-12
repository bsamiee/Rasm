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

const mountHost = (port: chrome.runtime.Port, open: typeof Message.HostIn.cases.Open.Type, doc: Document = document) => {
    const emit = (_tag: (typeof Message.HostOut.Type)['_tag']): void => port.postMessage({ _tag, key: open.key });
    if (!doc.hasFocus() || !(doc instanceof HTMLDocument)) {
        emit('Blurred');
        port.disconnect();
        return;
    }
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
    const onEnd = (): void => {
        if (!isOpen() && (doc.hidden || surface.getAnimations().length < 1)) {
            finish();
        }
    };
    if (prior instanceof HTMLElement || prior instanceof SVGElement || prior instanceof MathMLElement) {
        on('beforetoggle', (e) => {
            if (e.newState === 'closed' && doc.activeElement === host) {
                prior.focus({ preventScroll: true });
            }
        });
    }
    END_EVENTS.forEach((type) => on(type, onEnd));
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
    if (open.reveal) {
        show();
    }
    emit('Mounted');
    return {
        Close: () => {
            input.abort();
            if (isOpen()) {
                surface.hidePopover();
                return;
            }
            finish();
        },
        Reveal: (next: typeof Message.HostIn.Type) => {
            if ('key' in next && next.key === open.key) {
                show();
            }
        },
        Theme: (next: typeof Message.HostIn.Type) => {
            if ('css' in next) {
                applyCss(next.css);
            }
        },
        Var: (next: typeof Message.HostIn.Type) => {
            if ('name' in next) {
                surface.style.setProperty(next.name, next.value);
            }
        },
    } as const;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

if (!(GUARD in globalThis)) {
    Reflect.set(globalThis, GUARD, true);
    const mounts = new WeakMap<chrome.runtime.Port, ReturnType<typeof mountHost>>();
    browser.runtime.onConnect.addListener((port) => {
        if (port.name === 'varaq-host') {
            const close = () => mounts.get(port)?.Close();
            port.onMessage.addListener((message: typeof Message.HostIn.Type) => {
                if (message._tag === 'Open') {
                    close();
                    mounts.set(port, mountHost(port, message));
                    return;
                }
                mounts.get(port)?.[message._tag](message);
            });
            port.onDisconnect.addListener(close);
        }
    });
}
