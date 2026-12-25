import { Array, Duration, Effect, MutableHashMap, Number, Schema, Stream, UndefinedOr } from 'effect';
import { Mount } from 'effect/ui';
import { Boxes } from '#/boxes';
import { CoordinateSpace } from '#/coordinate-space';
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
    readonly space: CoordinateSpace;
    readonly from: Point;
    readonly itemBoxes: MutableHashMap.MutableHashMap<string, DOMRect>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toContent = ({ scrollLeft, scrollTop }: Element, space: CoordinateSpace): DOMMatrix => new DOMMatrix().translate(scrollLeft, scrollTop).multiply(space.fromClient());

const boxOf = (element: Element, content: DOMMatrix): DOMRect => {
    const { left, right, top, bottom } = element.getBoundingClientRect();
    const corner = (x: number, y: number) => content.transformPoint({ x, y });
    const hull = new DOMQuad(corner(left, top), corner(right, top), corner(right, bottom), corner(left, bottom)).getBounds();
    const { offsetWidth, offsetHeight } = element instanceof HTMLElement ? element : { offsetWidth: hull.width, offsetHeight: hull.height };
    return new DOMRect(hull.x + (hull.width - offsetWidth) / 2, hull.y + (hull.height - offsetHeight) / 2, offsetWidth, offsetHeight);
};

const findCovered = (node: Element, item: string, { from, itemBoxes, space }: Drawing, to: Point) => {
    const content = toContent(node, space);
    const { x, y } = content.transformPoint(to);
    const box = new DOMRect(Number.min(from.x, x), Number.min(from.y, y), Math.abs(x - from.x), Math.abs(y - from.y));
    node.querySelectorAll(`[${CSS.escape(item)}]`).forEach((element) => {
        MutableHashMap.set(itemBoxes, element.getAttribute(item) ?? '', boxOf(element, content));
    });
    return { box, ids: Array.fromIterable(itemBoxes).flatMap(([id, itemBox]) => (Boxes.intersects(itemBox, box) ? [id] : [])) };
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
    const moveArgs = ({ item, ignore = `:is([${CSS.escape(item)}], :any-link, button, input, select, textarea, label, summary, :read-write)`, threshold, hold = Duration.millis(250), disabled }: typeof Args.Type) => ({ threshold, ignore, hold, disabled });
    const moves = EdgeScroll.stream(node, Move.stream(node, moveArgs(args), Stream.map(changes, moveArgs)), (move) => (Move.Event.guards.Started(move) || Move.Event.guards.Moved(move) ? { x: move.x, y: move.y, over: node } : undefined));
    const startAt = (point: Point): Drawing => {
        const space = new CoordinateSpace(node);
        return { space, from: toContent(node, space).transformPoint(point), itemBoxes: MutableHashMap.empty() };
    };
    return withLatest(args, changes, moves).pipe(
        Stream.mapAccum(
            () => startAt({ x: 0, y: 0 }),
            (last, [move, { item }]) => {
                const drawing = Move.Event.guards.Started(move) ? startAt(move) : last;
                const coverTo = (pointer: Point & Parameters<typeof combine>[0]) => {
                    const { box, ids } = findCovered(node, item, drawing, pointer);
                    paint(node, box);
                    return ListSelection.Event.Covered({ ids, combine: combine(pointer) });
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
