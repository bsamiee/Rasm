import { Array, Number, Option, Result, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { scrollers } from '#/scroll/scrollers';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ item: Schema.String, ids: Schema.String.pipe(Schema.Array, Schema.optional), axis: Schema.optional(Schema.Literals(['inline', 'block'])), requested: Schema.optional(Schema.String) });

const Event = Schema.Struct({ id: Schema.String, scrolled: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixels = (length: string, extent: number) => ((globalThis.Number.parseFloat(length) || 0) * (length.endsWith('%') ? extent : 100)) / 100;

const sides = {
    block: { padding: 'scrollPaddingBlockStart', margin: 'scrollMarginBlockStart', extent: 'clientHeight', content: 'scrollHeight', offset: 'scrollTop', start: 'top', end: 'bottom' },
    inline: { padding: 'scrollPaddingInlineStart', margin: 'scrollMarginInlineStart', extent: 'clientWidth', content: 'scrollWidth', offset: 'scrollLeft', start: 'left', end: 'right' },
} as const;

const resting = (node: HTMLElement, { item, ids, axis = 'block', requested }: typeof Args.Type): Option.Option<string> => {
    const wanted = ids && new Set(ids);
    const items = Array.fromIterable((ids === undefined ? node : node.ownerDocument).querySelectorAll(`[${CSS.escape(item)}]`)).flatMap((element) => {
        const id = element.getAttribute(item) ?? '';
        return wanted?.has(id) === false ? [] : [{ id, element }];
    });
    return Option.gen(function* () {
        const { element: scroller, frame } = yield* Option.flatMap(Array.head(items), ({ element }) => Array.head(scrollers(element.parentElement ?? element)));
        const side = sides[axis];
        const style = getComputedStyle(scroller);
        const mirrored = axis === 'inline' && style.direction === 'rtl';
        const extent = scroller[side.extent];
        const box = frame();
        const origin = pixels(style[side.padding], extent);
        const ended = Math.ceil(Math.abs(scroller[side.offset]) + extent) >= scroller[side.content];
        const placed = items.map(({ id, element }) => {
            const rect = element.getBoundingClientRect();
            return { id, start: (mirrored ? box[side.end] - rect[side.end] : rect[side.start] - box[side.start]) - origin - pixels(getComputedStyle(element)[side.margin], extent) };
        });
        const seen = placed.filter(({ start }) => start > -1 && start < extent - 1);
        const arrived = Array.sortWith(
            placed.filter(({ start }) => start < 1),
            ({ start }) => start,
            Number.Order,
        );
        const { id } = yield* Option.firstSomeOf([...(ended ? [Array.findFirst(seen, (candidate) => candidate.id === requested), Array.last(seen)] : []), Array.last(arrived)]);
        return id;
    });
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    changes.pipe(
        Stream.switchMap((now) =>
            Stream.fromEventListener(node.ownerDocument, 'scrollend', { capture: true }).pipe(
                Stream.as(true),
                Stream.prepend([false]),
                Stream.filterMap((scrolled) => Option.match(resting(node, now), { onNone: () => Result.failVoid, onSome: (id) => Result.succeed({ id, scrolled }) })),
            ),
        ),
        Stream.changesWith((one, other) => one.id === other.id),
    );

const ScrollSpy = Object.assign(Mount.makeStream('ScrollSpy', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrollSpy };
