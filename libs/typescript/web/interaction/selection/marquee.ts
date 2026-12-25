import { Array, Effect, MutableHashMap, Number, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Move } from '#/pointer/move';
import { EdgeScroll } from '#/scroll/edge';
import { withLatest } from '#/with-latest';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ item: Schema.String, ignore: Schema.optional(Schema.String), disabled: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Covered: { ids: Schema.Array(Schema.String), combine: Schema.Literals(['replace', 'add', 'invert']) }, Settled: {}, Restored: {} });

interface Point {
    readonly x: number;
    readonly y: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const inContent = (node: Element, { x, y }: Point): Point => {
    const { left, top } = node.getBoundingClientRect();
    return { x: x - left - node.clientLeft + node.scrollLeft, y: y - top - node.clientTop + node.scrollTop };
};

const box = (from: Point, to: Point) => ({ x: Number.min(from.x, to.x), y: Number.min(from.y, to.y), width: Math.abs(to.x - from.x), height: Math.abs(to.y - from.y) });

const cover = (node: Element, item: string, known: MutableHashMap.MutableHashMap<string, DOMRect>, { x, y, width, height }: ReturnType<typeof box>): readonly string[] => {
    node.querySelectorAll(`[${CSS.escape(item)}]`).forEach((element) => {
        const rect = element.getBoundingClientRect();
        const at = inContent(node, { x: rect.left, y: rect.top });
        MutableHashMap.set(known, element.getAttribute(item) ?? '', new DOMRect(at.x, at.y, rect.width, rect.height));
    });
    return Array.fromIterable(known).flatMap(([id, rect]) => (Math.round(rect.left) < x + width && Math.round(rect.right) > x && Math.round(rect.top) < y + height && Math.round(rect.bottom) > y ? [id] : []));
};

const combine = ({ shift, ctrl, meta }: { readonly shift: boolean; readonly ctrl: boolean; readonly meta: boolean }) => {
    const plain = shift ? 'add' : 'replace';
    return ctrl === meta ? plain : 'invert';
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> => {
    const drags = ({ item, ignore = `[${CSS.escape(item)}]`, disabled }: typeof Args.Type) => ({ threshold: 4, ignore, disabled });
    const paint = (drawn: Partial<ReturnType<typeof box>>) =>
        (['x', 'y', 'width', 'height'] as const).forEach((name) => {
            node.style.setProperty(`--marquee-${name}`, UndefinedOr.match(drawn[name], { onUndefined: () => null, onDefined: (length) => `${length}px` }));
        });
    return withLatest(args, changes, Move.stream(node, drags(args), Stream.map(changes, drags))).pipe(
        Stream.mapAccum(
            (): { readonly from: Point; readonly known: MutableHashMap.MutableHashMap<string, DOMRect> } => ({ from: { x: 0, y: 0 }, known: MutableHashMap.empty() }),
            (drawing, [move, { item }]) => (Move.Event.guards.Started(move) ? ([{ from: inContent(node, move), known: MutableHashMap.empty<string, DOMRect>() }, []] as const) : ([drawing, [{ ...drawing, move, item }]] as const)),
        ),
        Stream.switchMap(({ from, known, move, item }) => {
            const covers = (to: Point, held: Parameters<typeof combine>[0]) => {
                const drawn = box(from, inContent(node, to));
                paint(drawn);
                return Event.Covered({ ids: cover(node, item, known, drawn), combine: combine(held) });
            };
            return Move.Event.matchOrElse(
                move,
                { Moved: (moved) => EdgeScroll.stream(node, Stream.succeed(Struct.pick(moved, ['x', 'y']))).pipe(Stream.map((to) => covers(to, moved))), Ended: (ended) => Stream.fromIterable([covers(ended, ended), Event.Settled()]), Cancelled: () => Stream.succeed(Event.Restored()) },
                () => Stream.empty,
            );
        }),
        Stream.changesWith((one, other) => Event.guards.Covered(one) && Event.guards.Covered(other) && one.combine === other.combine && Array.makeEquivalence<string>(Object.is)(one.ids, other.ids)),
        Stream.tap((event) => (Event.guards.Covered(event) ? Effect.void : Effect.sync(() => paint({})))),
    );
};

const MarqueeSelection = Object.assign(Mount.makeStream('MarqueeSelection', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { MarqueeSelection };
