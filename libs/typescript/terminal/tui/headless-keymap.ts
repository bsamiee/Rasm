import type { OpenTui } from '@effect/ui-opentui';
import { Keymap, type KeymapEvent, type KeymapHost } from '@opentui/keymap';
import { registerDefaultKeys } from '@opentui/keymap/addons';
import { Function } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class KeyPress implements KeymapEvent {
    readonly name: string;
    readonly ctrl: boolean;
    readonly shift: boolean;
    readonly meta: boolean;
    defaultPrevented = false;
    propagationStopped = false;

    constructor({ key, ctrl, shift, meta }: Pick<OpenTui.KeyPayload, 'key' | 'ctrl' | 'shift' | 'meta'>) {
        this.name = key;
        this.ctrl = ctrl;
        this.shift = shift;
        this.meta = meta;
    }

    preventDefault(): void {
        this.defaultPrevented = true;
    }

    stopPropagation(): void {
        this.propagationStopped = true;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const headlessKeymap = () => {
    const listeners = new Set<(event: KeyPress) => void>();
    const unheard = () => Function.constVoid;
    const host: KeymapHost<object, KeyPress> = {
        metadata: { platform: 'unknown', primaryModifier: 'ctrl', modifiers: { ctrl: 'supported', shift: 'supported', meta: 'supported', super: 'unsupported', hyper: 'unsupported' } },
        rootTarget: {},
        isDestroyed: false,
        getFocusedTarget: Function.constNull,
        getParentTarget: Function.constNull,
        isTargetDestroyed: Function.constFalse,
        onKeyPress: (listener) => {
            listeners.add(listener);
            return () => {
                listeners.delete(listener);
            };
        },
        onKeyRelease: unheard,
        onFocusChange: unheard,
        onTargetDestroy: unheard,
        createCommandEvent: () => new KeyPress({ key: '', ctrl: false, shift: false, meta: false }),
    };
    const keymap = new Keymap(host);
    registerDefaultKeys(keymap);
    return {
        keymap,
        press: (key: OpenTui.KeyPayload): boolean => {
            const event = new KeyPress(key);
            listeners.forEach((listener) => {
                listener(event);
            });
            return event.defaultPrevented;
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { headlessKeymap };
