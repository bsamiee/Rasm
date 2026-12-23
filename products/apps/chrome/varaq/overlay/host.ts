import { Function, MutableRef, UndefinedOr } from 'effect';
import { Defaults } from '#/defaults';
import type { Message } from '#/message';
import { release } from '#/overlay/release';

// --- [VALUES] --------------------------------------------------------------------------

const GUARD = Symbol.for(Defaults.ports.overlay);

// --- [OPERATIONS] ----------------------------------------------------------------------

const deepActive = (root: DocumentOrShadowRoot): Element | null => {
    const active = root.activeElement;
    const shadow = active instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(active) : null;
    return shadow === null ? active : (deepActive(shadow) ?? active);
};

const mountHost = (port: chrome.runtime.Port, open: typeof Message.HostIn.cases.Open.Type, doc: HTMLDocument) => {
    const emit = (_tag: (typeof Message.HostOut.Type)['_tag']): void => port.postMessage({ _tag, key: open.key });
    doc.querySelector(Defaults.ports.overlay)?.remove();
    const host = doc.createElement(Defaults.ports.overlay);
    const surface = doc.createElement('div');
    const frame = doc.createElement('iframe');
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
    surface.addEventListener('beforetoggle', ({ newState }) => {
        const restore = newState === 'closed' && doc.activeElement === host;
        (restore ? globalThis : undefined)?.focus();
        (restore && (prior instanceof HTMLElement || prior instanceof SVGElement) ? prior : undefined)?.focus({ preventScroll: true });
    });
    surface.addEventListener('pointerdown', ({ target }) => (target === surface ? emit('Dismissed') : undefined), inOpts);
    release.listen(input.signal, () => emit('Released'));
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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

(GUARD in globalThis || !Reflect.set(globalThis, GUARD, true) ? undefined : browser.runtime.onConnect)?.addListener((candidate) => {
    UndefinedOr.match(candidate.name === Defaults.hostPort ? candidate : undefined, {
        onUndefined: Function.constVoid,
        onDefined: (port) => {
            const mount = MutableRef.make<ReturnType<typeof mountHost> | undefined>(undefined);
            const close = () => MutableRef.get(mount)?.Close();
            const receive: { readonly [K in (typeof Message.HostIn.Type)['_tag']]: (message: Extract<typeof Message.HostIn.Type, { readonly _tag: K }>) => void } = {
                Open: (open) => {
                    close();
                    UndefinedOr.match(document.hasFocus() && document instanceof HTMLDocument ? document : undefined, {
                        onUndefined: () => {
                            port.postMessage({ _tag: 'Blurred', key: open.key });
                            port.disconnect();
                        },
                        onDefined: (doc) => {
                            MutableRef.set(mount, mountHost(port, open, doc));
                        },
                    });
                },
                Close: close,
                Reveal: () => MutableRef.get(mount)?.Reveal(),
                Theme: (message) => MutableRef.get(mount)?.Theme(message),
                Var: (message) => MutableRef.get(mount)?.Var(message),
            };
            port.onMessage.addListener(<K extends (typeof Message.HostIn.Type)['_tag']>(message: Extract<typeof Message.HostIn.Type, { readonly _tag: K }>) => receive[message._tag](message));
            port.onDisconnect.addListener(close);
        },
    });
});
