import { Array, Context, Effect, MutableRef, Schema, Stream } from 'effect';
import { Component, Mount } from 'effect/ui';
import { createFocusTrap, type FocusTrap } from 'focus-trap';
import { isFocusable } from 'tabbable';
import { ancestors } from '#/ancestors';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ initial: Schema.optional(Schema.String), contain: Schema.optional(Schema.Boolean), restore: Schema.optional(Schema.Boolean) });

interface Region {
    readonly node: HTMLElement;
    readonly opener: HTMLElement | SVGElement | undefined;
    readonly trap: FocusTrap;
}

const OpenRegions = Context.Reference<MutableRef.MutableRef<readonly Region[]>>('@rasm/web-interaction/focus/scope/OpenRegions', { defaultValue: () => MutableRef.make<readonly Region[]>([]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const arrange = (open: MutableRef.MutableRef<readonly Region[]>, change: (regions: readonly Region[]) => readonly Region[]): void => {
    const regions = MutableRef.updateAndGet(open, change);
    const holds = (nodes: readonly HTMLElement[], inner: Element | undefined) => inner !== undefined && nodes.some((node) => node.contains(inner));
    regions.forEach(({ node, trap }) => {
        trap.updateContainerElements(Array.reduce(regions, [node], (nodes, other) => (holds(nodes, other.opener) && !holds(nodes, other.node) ? [...nodes, other.node] : nodes)));
    });
};

const recover = (node: HTMLElement): Stream.Stream<never> =>
    track<undefined, { readonly control?: Element }, never>(
        {
            initial: {},
            listeners: [
                [
                    node.ownerDocument,
                    {
                        focusin: (_, event) => {
                            const [control] = event.composedPath();
                            return { state: event.composedPath().includes(node) && control instanceof Element ? { control } : {} };
                        },
                        pointerdown: ({ control }, event) => (control === undefined || event.composedPath().includes(control) ? undefined : { state: {} }),
                    },
                    { capture: true },
                ],
            ],
            onFlush: ({ control }) => (control === undefined || isFocusable(control, { displayCheck: 'full-native' }) ? undefined : { state: {}, act: () => node.focus({ preventScroll: true }) }),
        },
        undefined,
    );

const FocusScope = Object.assign(
    Mount.make('FocusScope', { args: Args }, (node: HTMLElement, { initial, contain = true, restore = true }) =>
        Effect.gen(function* () {
            const open = yield* OpenRegions;
            const root = node.getRootNode();
            const active = () => (root instanceof ShadowRoot ? root.activeElement : null) ?? node.ownerDocument.activeElement;
            const initialElement = MutableRef.make(initial === undefined ? null : node.querySelector<HTMLElement>(initial));
            node.setAttribute('tabindex', node.getAttribute('tabindex') ?? '-1');
            yield* recover(node).pipe(Stream.runDrain, Effect.forkScoped({ startImmediately: true }));
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    const opener = active();
                    const trap = createFocusTrap(node, {
                        allowOutsideClick: true,
                        delayInitialFocus: false,
                        escapeDeactivates: false,
                        fallbackFocus: node,
                        initialFocus: () => MutableRef.getAndSet(initialElement, null) ?? undefined,
                        preventScroll: true,
                        returnFocusOnDeactivate: false,
                        tabbableOptions: { getShadowRoot: true },
                    });
                    arrange(open, Array.append({ node, opener: opener instanceof HTMLElement || opener instanceof SVGElement ? opener : undefined, trap }));
                    trap.activate();
                    return contain ? trap : trap.deactivate();
                }),
                (trap) =>
                    Effect.suspend(() => {
                        const opener = MutableRef.get(open).find((region) => region.node === node)?.opener;
                        const around = ancestors(node);
                        const giveBack = Effect.sync(() => {
                            const now = active() ?? node;
                            (restore && (node.contains(now) || around.includes(now)) ? opener : undefined)?.focus({ preventScroll: true });
                        });
                        arrange(open, (regions) => regions.filter((region) => region.node !== node).map((region) => (region.opener !== undefined && node.contains(region.opener) ? { ...region, opener } : region)));
                        trap.pause();
                        return giveBack.pipe(Effect.andThen(Effect.yieldNow), Effect.andThen(giveBack), Effect.andThen(Effect.sync(() => trap.deactivate())));
                    }),
            );
            return Component.noop;
        }),
    ),
    { Args },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusScope };
