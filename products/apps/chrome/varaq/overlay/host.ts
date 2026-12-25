import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { MutableRef, Option } from 'effect';
import { Defaults } from '#/defaults';
import type { Message } from '#/message';
import { release } from '#/overlay/release';

// --- [VALUES] --------------------------------------------------------------------------

const GUARD = Symbol.for(Defaults.ports.overlay);

// --- [OPERATIONS] ----------------------------------------------------------------------

const mountPanel = (overlay: ExtensionOverlay<'div'>, { src, title, panelBlock, reveal }: typeof Message.HostIn.cases.Open.Type, emit: (_tag: (typeof Message.HostOut.Type)['_tag']) => void) => {
    const { popover } = overlay;
    const listening = new AbortController();
    const options = { capture: true, signal: listening.signal };
    const frame = Object.assign(document.createElement('iframe'), { src, title, allow: 'keyboard-map' } satisfies Partial<HTMLIFrameElement>);
    const resize = (block: number): void => popover.style.setProperty('--panel-block', `${block}px`);
    resize(panelBlock);
    popover.replaceChildren(frame);
    popover.addEventListener('pointerdown', ({ target }) => (target === popover ? emit('Dismissed') : undefined), options);
    release.listen(listening.signal, () => emit('Released'));
    (reveal ? frame : undefined)?.focus();
    emit('Mounted');
    return {
        Close: () => {
            listening.abort();
            overlay.close();
        },
        Reveal: () => {
            overlay.reveal();
            frame.contentWindow?.focus();
        },
        Theme: ({ css }: typeof Message.HostIn.cases.Theme.Type) => overlay.style(css),
        Resize: (message: typeof Message.HostIn.cases.Resize.Type) => resize(message.panelBlock),
    } as const;
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

(GUARD in globalThis || !Reflect.set(globalThis, GUARD, true) ? undefined : browser.runtime.onConnect)?.addListener((port) => {
    const panel = MutableRef.make<ReturnType<typeof mountPanel> | undefined>(undefined);
    const close = () => MutableRef.get(panel)?.Close();
    const receive: { readonly [K in (typeof Message.HostIn.Type)['_tag']]: (message: Extract<typeof Message.HostIn.Type, { readonly _tag: K }>) => void } = {
        Open: (open) => {
            const emit = (_tag: (typeof Message.HostOut.Type)['_tag']): void => port.postMessage({ _tag, key: open.key });
            close();
            Option.match(document.hasFocus() ? ExtensionOverlay.open({ tag: Defaults.ports.overlay, popover: 'div', css: open.css, zoom: open.zoom, deferred: !open.reveal }) : Option.none(), {
                onNone: () => {
                    emit('Blurred');
                    port.disconnect();
                },
                onSome: (overlay) => MutableRef.set(panel, mountPanel(overlay, open, emit)),
            });
        },
        Close: close,
        Reveal: () => MutableRef.get(panel)?.Reveal(),
        Theme: (message) => MutableRef.get(panel)?.Theme(message),
        Resize: (message) => MutableRef.get(panel)?.Resize(message),
    };
    (port.name === Defaults.hostPort ? port.onMessage : undefined)?.addListener(<K extends (typeof Message.HostIn.Type)['_tag']>(message: Extract<typeof Message.HostIn.Type, { readonly _tag: K }>) => receive[message._tag](message));
    port.onDisconnect.addListener(close);
});
