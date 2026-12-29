import { Array, Effect, Function, MutableRef, Schema, Stream } from 'effect';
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const regionsOf = Function.memoize((_document: Document) => MutableRef.make<readonly Region[]>([]));

const arrange = (open: MutableRef.MutableRef<readonly Region[]>, change: (regions: readonly Region[]) => readonly Region[]): void => {
    const regions = MutableRef.updateAndGet(open, change);
    const holds = (nodes: readonly HTMLElement[], inner: Element | undefined) => inner !== undefined && nodes.some((node) => node.contains(inner));
    regions.forEach(({ node, trap }) => {
        trap.updateContainerElements(Array.reduce(regions, [node], (nodes, other) => (holds(nodes, other.opener) && !holds(nodes, other.node) ? [...nodes, other.node] : nodes)));
    });
};

const recover = (node: HTMLElement) => {
    const focusin = (_: Element | undefined, event: FocusEvent) => {
        const path = event.composedPath();
        const [control] = path;
        return { state: path.includes(node) && control instanceof Element ? control : undefined };
    };
    const pointerdown = (control: Element | undefined, event: PointerEvent) => (control !== undefined && !event.composedPath().includes(control) ? { state: undefined } : undefined);
    return track<undefined, Element | undefined, never>(
        { initial: undefined, listeners: [[node.ownerDocument, { focusin, pointerdown }, { capture: true }]], onFlush: (control) => (control === undefined || isFocusable(control, { displayCheck: 'full-native' }) ? undefined : { state: undefined, act: () => node.focus({ preventScroll: true }) }) },
        undefined,
    );
};

const FocusScope = Object.assign(
    Mount.make('FocusScope', { args: Args }, (node: HTMLElement, { initial, contain = true, restore = true }) =>
        Effect.gen(function* () {
            const open = regionsOf(node.ownerDocument);
            const root = node.getRootNode();
            const active = () => (root instanceof ShadowRoot ? root.activeElement : null) ?? node.ownerDocument.activeElement;
            const initialElement = MutableRef.make(initial === undefined ? null : node.querySelector<HTMLElement>(initial));
            node.setAttribute('tabindex', node.getAttribute('tabindex') ?? '-1');
            yield* recover(node).pipe(Stream.runDrain, Effect.forkScoped({ startImmediately: true }));
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    const opener = active();
                    const trap = createFocusTrap(node, {
                        document: node.ownerDocument,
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
                        const opener = MutableRef.get(open).find((region) => region.trap === trap)?.opener;
                        const around = ancestors(node);
                        const giveBack = Effect.sync(() => {
                            const now = active() ?? node;
                            (restore && (node.contains(now) || around.includes(now)) ? opener : undefined)?.focus({ preventScroll: true });
                        });
                        arrange(open, (regions) => regions.filter((region) => region.trap !== trap).map((region) => (region.opener !== undefined && node.contains(region.opener) ? { ...region, opener } : region)));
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
