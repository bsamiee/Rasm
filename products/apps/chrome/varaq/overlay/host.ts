import type { Message } from '#/message';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GUARD = Symbol.for('@rasm/varaq/host');
const TAG = 'varaq-switcher';
const END_EVENTS = ['toggle', 'transitionend', 'animationend'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const deepActive = (root: DocumentOrShadowRoot): Element | null => {
    const active = root.activeElement;
    const shadow = active instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(active) : null;
    return shadow === null ? active : (deepActive(shadow) ?? active);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

if (!(GUARD in globalThis)) {
    Reflect.set(globalThis, GUARD, true);
    browser.runtime.onConnect.addListener((port) => {
        if (port.name !== 'varaq-host') {
            return;
        }
        const slot: [((message?: typeof Message.HostIn.Type) => void) | undefined] = [undefined];
        port.onMessage.addListener((message: typeof Message.HostIn.Type) => {
            if (message._tag !== 'Open') {
                slot[0]?.(message);
                return;
            }
            const { key, src, title, style: vars, css, reveal } = message;
            const emit = (_tag: (typeof Message.HostOut.Type)['_tag']): void => {
                port.postMessage({ _tag, key });
            };
            slot[0]?.();
            if (!document.hasFocus() || !(document instanceof HTMLDocument)) {
                emit('Blurred');
                port.disconnect();
                return;
            }
            document.querySelector(TAG)?.remove();
            const make = <K extends keyof HTMLElementTagNameMap>(tag: K) => document.createElement(tag);
            const host = document.createElement(TAG);
            const root = host.attachShadow({ mode: 'closed' });
            const surface = make('div');
            const frame = make('iframe');
            const sheet = new CSSStyleSheet();
            const cleanup = new AbortController();
            const opts = { signal: cleanup.signal };
            const prior = deepActive(document);
            const { style } = surface;
            const isOpen = (): boolean => surface.matches(':popover-open');
            const show = (): void => {
                surface.inert = false;
                surface.togglePopover(true);
                frame.focus();
            };
            sheet.replaceSync(css);
            root.adoptedStyleSheets = [sheet];
            host.style.cssText = 'all:initial!important';
            surface.popover = 'manual';
            surface.inert = !reveal;
            style.cssText = vars;
            frame.src = src;
            frame.title = title;
            frame.allow = 'keyboard-map';
            surface.append(frame);
            root.append(surface);
            document.documentElement.append(host);
            surface.addEventListener(
                'beforetoggle',
                ({ newState }) => {
                    if (newState === 'closed' && document.activeElement === host && prior instanceof HTMLElement) {
                        prior.focus({ preventScroll: true });
                    }
                },
                opts,
            );
            END_EVENTS.forEach((name) =>
                surface.addEventListener(
                    name,
                    () => {
                        if (!isOpen() && (document.hidden || surface.getAnimations().length === 0)) {
                            host.remove();
                        }
                    },
                    opts,
                ),
            );
            surface.addEventListener(
                'pointerdown',
                ({ target }) => {
                    if (target === surface) {
                        emit('Dismissed');
                    }
                },
                opts,
            );
            globalThis.addEventListener(
                'keyup',
                (event) => {
                    if (event.key === 'Alt') {
                        event.preventDefault();
                    }
                    if (!event.altKey && !event.ctrlKey && !event.metaKey) {
                        emit('Released');
                    }
                },
                { capture: true, signal: cleanup.signal },
            );
            slot[0] = (next) => {
                if (next === undefined || next._tag === 'Close') {
                    slot[0] = undefined;
                    cleanup.abort();
                    if (isOpen()) {
                        surface.hidePopover();
                        return;
                    }
                    host.remove();
                    return;
                }
                if (next._tag === 'Reveal' && next.key === key) {
                    show();
                    return;
                }
                if (next._tag === 'Theme') {
                    sheet.replaceSync(next.css);
                    return;
                }
                if (next._tag === 'Var') {
                    style.setProperty(next.name, next.value);
                }
            };
            if (reveal) {
                show();
            }
            emit('Mounted');
        });
        port.onDisconnect.addListener(() => slot[0]?.());
    });
}
