import { Array, Context, Effect, MutableRef, Option, Schema, Stream } from 'effect';
import { Component, Mount } from 'effect/ui';
import { createFocusTrap } from 'focus-trap';
import { isFocusable } from 'tabbable';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ initial: Schema.optional(Schema.String), contain: Schema.optional(Schema.Boolean), restore: Schema.optional(Schema.Boolean) });

interface Region {
    readonly node: Element;
    readonly opener: Element | null;
}

const Open = Context.Reference<MutableRef.MutableRef<readonly Region[]>>('@rasm/web-interaction/focus/scope/Open', { defaultValue: () => MutableRef.make<readonly Region[]>([]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const close = (open: MutableRef.MutableRef<readonly Region[]>, node: Element): Element | null => {
    const regions = MutableRef.get(open);
    const at = regions.findIndex((region) => region.node === node);
    const opener = regions[at]?.opener ?? null;
    MutableRef.set(
        open,
        regions.filter((region) => region.node !== node).map((region, index) => (index === at && region.opener !== null && node.contains(region.opener) ? { ...region, opener } : region)),
    );
    return at === regions.length - 1 ? opener : null;
};

const recover = (node: HTMLElement): Stream.Stream<never> =>
    track<undefined, { readonly focused?: Element | undefined; readonly lost?: Element | undefined }, never>(
        {
            initial: {},
            listeners: [
                [
                    node.ownerDocument,
                    {
                        focusin: (_, event) => {
                            const [focused] = event.composedPath();
                            return { state: { focused: event.composedPath().includes(node) && focused instanceof Element ? focused : undefined } };
                        },
                        pointerdown: ({ focused }, event) => (focused === undefined || event.composedPath().includes(focused) ? undefined : { state: {} }),
                    },
                    { capture: true },
                ],
            ],
            flushed: ({ focused }) => (focused === undefined || isFocusable(focused) ? undefined : { state: { lost: focused } }),
            draw: ({ lost }, before) => (lost === undefined || lost === before.lost ? undefined : node)?.focus({ preventScroll: true }),
        },
        undefined,
    );

const FocusScope = Object.assign(
    Mount.make('FocusScope', { args: Args }, (node: HTMLElement, { initial, contain = true, restore = true }) =>
        Effect.gen(function* () {
            const open = yield* Open;
            const returns = MutableRef.make(Option.none<HTMLElement | SVGElement>());
            const root = node.getRootNode();
            const focused = () => (root instanceof ShadowRoot ? root.activeElement : null) ?? node.ownerDocument.activeElement;
            MutableRef.update(open, Array.append({ node, opener: focused() }));
            yield* recover(node).pipe(Stream.runDrain, Effect.forkScoped({ startImmediately: true }));
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    const trap = createFocusTrap(node, {
                        allowOutsideClick: true,
                        delayInitialFocus: false,
                        escapeDeactivates: false,
                        fallbackFocus: node,
                        preventScroll: true,
                        returnFocusOnDeactivate: restore,
                        setReturnFocus: () =>
                            returns.pipe(
                                MutableRef.get,
                                Option.getOrElse(() => false as const),
                            ),
                        tabbableOptions: { getShadowRoot: true },
                        ...(initial !== undefined && { initialFocus: initial }),
                    }).activate();
                    return contain ? trap : trap.pause();
                }),
                (trap) =>
                    Effect.sync(() => {
                        const opener = close(open, node);
                        const now = focused();
                        const stays = now !== null && now !== node.ownerDocument.body && !node.contains(now);
                        MutableRef.set(returns, !stays && (opener instanceof HTMLElement || opener instanceof SVGElement) ? Option.some(opener) : Option.none());
                        trap.deactivate();
                    }),
            );
            return Component.noop;
        }),
    ),
    { Args },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusScope };
