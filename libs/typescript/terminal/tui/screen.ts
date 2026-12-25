import { type OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { type BaseRenderable, type BoxRenderable, ScrollBoxRenderable } from '@opentui/core';
import { Array, Effect, Layer, Number, Option, Queue, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Component, Mount, UiAtom } from 'effect/ui';

// --- [VALUES] --------------------------------------------------------------------------

const EXTENTS = { top: 'height', bottom: 'height', left: 'width', right: 'width' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Size = Pick<OpenTui.Rect, 'width' | 'height'>;

interface Reservation {
    readonly node: BoxRenderable;
    readonly side: keyof typeof EXTENTS;
    readonly extent: number;
}

const viewport = Atom.make<Size>({ width: 0, height: 0 }).pipe(Atom.keepAlive);

const reservations = Atom.make<readonly Reservation[]>([]).pipe(Atom.keepAlive);

const safeArea = Atom.make((get): OpenTui.Rect => {
    const { width, height } = get(viewport);
    const reservedExtent = (side: Reservation['side']) => Number.sumAll(get(reservations).flatMap((reservation) => (reservation.side === side ? [reservation.extent] : [])));
    return { x: reservedExtent('left'), y: reservedExtent('top'), width: Math.max(0, width - reservedExtent('left') - reservedExtent('right')), height: Math.max(0, height - reservedExtent('top') - reservedExtent('bottom')) };
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const measure = Mount.makeStream('@rasm/tui/Screen/Measure', {}, (node: BoxRenderable) =>
    Stream.callback<BoxRenderable>((queue) => {
        const report = () => {
            Queue.offerUnsafe(queue, node);
        };
        return Effect.acquireRelease(
            Effect.sync(() => {
                node.on('resize', report);
                report();
            }),
            () => Effect.sync(() => node.off('resize', report)),
        );
    }),
);

const pathToRoot = (node: BaseRenderable) => Array.unfold<BaseRenderable | null, BaseRenderable>(node, (next) => Option.map(Option.fromNullishOr(next), (current) => [current, current.parent]));

const TuiScreen = {
    layer: (size: Size) =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const { listen } = yield* OpenTuiSubscription.GlobalEvents;
                registry.set(viewport, size);
                yield* Effect.acquireRelease(
                    Effect.sync(() => listen('resize', ({ width, height }) => registry.set(viewport, { width, height }))),
                    (detach) => Effect.sync(detach),
                );
            }),
        ),

    shared: {
        viewport: UiAtom.share(
            Atom.make((get) => get(viewport)),
            { name: 'Viewport' },
        ),
        safeArea: UiAtom.share(safeArea, { name: 'SafeArea' }),
    },

    measure,

    pathToRoot,

    reserve: Mount.make('@rasm/tui/Screen/Reserve', { args: { side: Schema.Literals(Struct.keys(EXTENTS)) } }, (node: BoxRenderable, { side }) =>
        AtomRegistry.AtomRegistry.use((registry) => {
            const withoutNode = Array.filter<Reservation>((reservation) => reservation.node !== node);
            return Mount.run(measure, { node, args: {}, send: (box) => Effect.sync(() => registry.update(reservations, (current) => [...withoutNode(current), { node, side, extent: box[EXTENTS[side]] }])) }).pipe(Effect.ensuring(Effect.sync(() => registry.update(reservations, withoutNode))), Effect.as(Component.noop));
        }),
    ),

    reveal: Mount.make('@rasm/tui/Screen/Reveal', { args: { active: Schema.Boolean, child: Schema.optional(Schema.Int) } }, (node: BoxRenderable, _, changes) =>
        changes.pipe(
            Stream.filter(({ active }) => active),
            Stream.runForEach(({ child }) =>
                Effect.sync(() =>
                    Option.map(
                        Array.findFirst(pathToRoot(node), (ancestor) => ancestor instanceof ScrollBoxRenderable),
                        (box) => {
                            box.scrollChildIntoView(UndefinedOr.match(child, { onUndefined: () => node, onDefined: (index) => node.getChildren()[index] ?? node }));
                        },
                    ),
                ),
            ),
            Effect.as(Component.noop),
        ),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiScreen };
