import { activateHotkeysProviderScope, getHotkeysProviderScopeKey } from '@tanstack/hotkeys/adapter';
import { MutableRef, Schema, type Stream } from 'effect';
import { Mount } from 'effect/ui';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const attribute = 'data-key-scope';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ scope: Schema.String, active: Schema.optional(Schema.Boolean), exclusive: Schema.optional(Schema.Union([Schema.Boolean, Schema.Struct({ allow: Schema.Array(Schema.String) })])) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const scopeOf = (element: Element | null): string => element?.closest(`[${attribute}]`)?.getAttribute(attribute) ?? 'global';

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<never> => {
    const locate = (used: boolean, event: Event) => {
        const regions = event.composedPath().filter((each) => each instanceof Element && each.hasAttribute(attribute));
        return { state: regions.length === 0 ? used : regions.includes(node) };
    };
    const activation = MutableRef.make<{ readonly key: string; readonly release: () => void } | null>(null);
    const hold = (key: string | null) =>
        MutableRef.update(activation, (current) => {
            (current?.key === key ? null : current)?.release();
            const held = current?.key === key ? current : null;
            return key === null ? null : (held ?? { key, release: activateHotkeysProviderScope(key) });
        });
    return track<typeof Args.Type, boolean, never>(
        {
            initial: false,
            listeners: [[node.ownerDocument, { pointerdown: (_, event) => locate(false, event), focusin: locate }, { capture: true }]],
            draw: (used, _, now) => {
                node.setAttribute(attribute, now.scope);
                hold(getHotkeysProviderScopeKey({ scope: now.scope, active: now.active ?? used, exclusive: now.exclusive, parent: scopeOf(node.parentElement) }));
            },
            clear: () => {
                hold(null);
                node.removeAttribute(attribute);
            },
        },
        args,
        changes,
    );
};

const KeyScope = Object.assign(Mount.makeStream('KeyScope', { args: Args, beforeCommit: true }, stream), { Args, stream, of: scopeOf });

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyScope };
