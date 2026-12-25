import { Effect, Schema } from 'effect';
import { Component, Mount } from 'effect/ui';
import { createFocusTrap } from 'focus-trap';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ initial: Schema.optional(Schema.String), contain: Schema.optional(Schema.Boolean), restore: Schema.optional(Schema.Boolean) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const FocusScope = Mount.make('FocusScope', { args: Args }, (node: HTMLElement, { initial, contain = true, restore = true }) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const trap = createFocusTrap(node, { allowOutsideClick: true, delayInitialFocus: false, escapeDeactivates: false, fallbackFocus: node, preventScroll: true, returnFocusOnDeactivate: restore, tabbableOptions: { getShadowRoot: true }, ...(initial !== undefined && { initialFocus: initial }) }).activate();
            return contain ? trap : trap.pause();
        }),
        (trap) => Effect.sync(() => trap.deactivate()),
    ).pipe(Effect.as(Component.noop)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusScope };
