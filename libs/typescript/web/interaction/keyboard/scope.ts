import { getHotkeyManager } from '@tanstack/hotkeys';
import { MutableRef, Schema, type Stream, UndefinedOr } from 'effect';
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
    const activation = MutableRef.make<{ readonly args: typeof Args.Type; readonly release: () => void } | undefined>(undefined);
    const hold = (nextArgs: typeof Args.Type | undefined) => {
        const last = MutableRef.get(activation);
        (last?.args === nextArgs ? undefined : last)?.release();
        MutableRef.set(activation, last?.args === nextArgs ? last : UndefinedOr.map(nextArgs, (now) => ({ args: now, release: getHotkeyManager().activateScope(now.scope, { parent: scopeOf(node.parentElement), exclusive: now.exclusive ?? false }) })));
    };
    return track<typeof Args.Type, boolean, never>(
        {
            initial: false,
            listeners: [[node.ownerDocument, { pointerdown: (_, event) => locate(false, event), focusin: locate }, { capture: true }]],
            draw: (used, _, now) => {
                node.setAttribute(attribute, now.scope);
                hold((now.active ?? used) ? now : undefined);
            },
            clear: () => {
                hold(undefined);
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
