import { Array, Duration, Effect, MutableHashMap, Number, Schema, Stream, UndefinedOr } from 'effect';
import { Mount } from 'effect/ui';
import { Boxes } from '#/boxes';
import { Move } from '#/pointer/move';
import { EdgeScroll } from '#/scroll/edge';
import { ListSelection } from '#/selection/list';
import { withLatest } from '#/with-latest';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ item: Schema.String, ignore: Schema.optional(Schema.String), threshold: Schema.optional(Schema.Finite), hold: Schema.optional(Schema.Duration), disabled: Schema.optional(Schema.Boolean) });

interface Point {
    readonly x: number;
    readonly y: number;
}

interface Drawing {
    readonly from: Point;
    readonly itemBoxes: MutableHashMap.MutableHashMap<string, DOMRect>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const originOf = (node: Element): Point => {
    const { left, top } = node.getBoundingClientRect();
    return { x: node.scrollLeft - left - node.clientLeft, y: node.scrollTop - top - node.clientTop };
};

const findCovered = (node: Element, item: string, { from, itemBoxes }: Drawing, to: Point) => {
    const origin = originOf(node);
    const x = to.x + origin.x;
    const y = to.y + origin.y;
    const box = new DOMRect(Number.min(from.x, x), Number.min(from.y, y), Math.abs(x - from.x), Math.abs(y - from.y));
    node.querySelectorAll(`[${CSS.escape(item)}]`).forEach((element) => {
        const { left, top, width, height } = element.getBoundingClientRect();
        MutableHashMap.set(itemBoxes, element.getAttribute(item) ?? '', new DOMRect(left + origin.x, top + origin.y, width, height));
    });
    return { box, ids: Array.fromIterable(itemBoxes).flatMap(([id, held]) => (Boxes.intersects(held, box) ? [id] : [])) };
};

const combine = ({ shift, ctrl, meta }: { readonly shift: boolean; readonly ctrl: boolean; readonly meta: boolean }) => {
    const plain = shift ? 'add' : 'replace';
    return ctrl === meta ? plain : 'invert';
};

const paint = (node: HTMLElement, box: Partial<Record<'x' | 'y' | 'width' | 'height', number>>): void =>
    (['x', 'y', 'width', 'height'] as const).forEach((name) => {
        node.style.setProperty(`--marquee-${name}`, UndefinedOr.match(box[name], { onUndefined: () => null, onDefined: (length) => `${length}px` }));
    });

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof ListSelection.Event.Type> => {
    const moveArgs = ({ item, ignore = `[${CSS.escape(item)}]`, threshold, hold = Duration.millis(250), disabled }: typeof Args.Type) => ({ threshold, ignore, hold, disabled });
    const moves = EdgeScroll.stream(node, Move.stream(node, moveArgs(args), Stream.map(changes, moveArgs)), (move) => (Move.Event.guards.Started(move) || Move.Event.guards.Moved(move) ? { x: move.x, y: move.y, over: node } : undefined));
    return withLatest(args, changes, moves).pipe(
        Stream.mapAccum(
            (): Drawing => ({ from: { x: 0, y: 0 }, itemBoxes: MutableHashMap.empty() }),
            (last, [move, { item }]) => {
                const origin = originOf(node);
                const drawing = Move.Event.guards.Started(move) ? { from: { x: move.x + origin.x, y: move.y + origin.y }, itemBoxes: MutableHashMap.empty<string, DOMRect>() } : last;
                const coverTo = (held: Point & Parameters<typeof combine>[0]) => {
                    const { box, ids } = findCovered(node, item, drawing, held);
                    paint(node, box);
                    return ListSelection.Event.Covered({ ids, combine: combine(held) });
                };
                const reports: readonly (typeof ListSelection.Event.Type)[] = Move.Event.matchOrElse(move, { Moved: (moved) => [coverTo(moved)], Ended: (ended) => [coverTo(ended), ListSelection.Event.Settled()], Cancelled: () => [ListSelection.Event.Restored()] }, () => []);
                return [drawing, reports] as const;
            },
        ),
        Stream.changesWith((one, other) => one._tag === 'Covered' && other._tag === 'Covered' && one.combine === other.combine && Array.makeEquivalence<string>(Object.is)(one.ids, other.ids)),
        Stream.tap(({ _tag }) => (_tag === 'Covered' ? Effect.void : Effect.sync(() => paint(node, {})))),
    );
};

const MarqueeSelection = Object.assign(Mount.makeStream('MarqueeSelection', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { MarqueeSelection };
