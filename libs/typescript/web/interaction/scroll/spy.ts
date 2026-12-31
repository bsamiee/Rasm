import { Array, Effect, Equal, MutableRef, Number, Option, Queue, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { Box } from '#/box';
import { scrollContainers } from '#/scroll/containers';

// --- [VALUES] --------------------------------------------------------------------------

const sides = {
    block: { margin: 'scrollMarginBlockStart', extent: 'clientHeight', content: 'scrollHeight', offset: 'scrollTop', start: 'top', end: 'bottom', free: 'y' },
    inline: { margin: 'scrollMarginInlineStart', extent: 'clientWidth', content: 'scrollWidth', offset: 'scrollLeft', start: 'left', end: 'right', free: 'x' },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ item: Schema.String, ids: Schema.String.pipe(Schema.Array, Schema.optional), axis: Schema.optional(Box.Axis), requestedSection: Schema.optional(Schema.String) });
const Event = Schema.Struct({ id: Schema.Option(Schema.String), scrolled: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const findCurrentId = (node: HTMLElement, { item, ids, axis = 'block', requestedSection }: typeof Args.Type): Option.Option<string> => {
    const allowedIds = ids && new Set(ids);
    const items = Array.fromIterable((ids === undefined ? node : node.ownerDocument).querySelectorAll(`[${CSS.escape(item)}]`)).flatMap((element) => {
        const id = element.getAttribute(item) ?? '';
        return allowedIds?.has(id) === false ? [] : [{ id, element }];
    });
    return Option.gen(function* () {
        const side = sides[axis];
        const { element: first } = yield* Array.head(items);
        const containers = scrollContainers(first.parentElement ?? first);
        const { element: container, snapport } = yield* Option.orElse(
            Array.findFirst(containers, ({ free }) => free[side.free]),
            () => Array.last(containers),
        );
        const isMirrored = axis === 'inline' && getComputedStyle(container).direction === 'rtl';
        const extent = container[side.extent];
        const box = snapport();
        const travelled = Math.abs(container[side.offset]);
        const isAtEnd = Math.ceil(travelled + extent) >= container[side.content];
        const positions = items.map(({ id, element }) => {
            const rect = element.getBoundingClientRect();
            return { id, isRequested: requestedSection === undefined ? element.matches(':target, :has(:target)') : id === requestedSection, start: (isMirrored ? box[side.end] - rect[side.end] : rect[side.start] - box[side.start]) - (globalThis.Number.parseFloat(getComputedStyle(element)[side.margin]) || 0) };
        });
        const visiblePositions = positions.filter(({ start }) => start > -1 && start < extent - 1);
        const reachedPositions = Array.sortWith(
            positions.filter(({ start }) => start < 1),
            ({ start }) => start,
            Number.Order,
        );
        const { id } = yield* Option.firstSomeOf([isAtEnd ? Array.findFirst(visiblePositions, ({ isRequested }) => isRequested) : Option.none(), isAtEnd && travelled > 0 ? Array.last(visiblePositions) : Option.none(), Array.last(reachedPositions)]);
        return id;
    });
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    Stream.callback<typeof Event.Type>(
        Effect.fnUntraced(function* (queue) {
            const signal = yield* Effect.abortSignal;
            const latestArgs = MutableRef.make(args);
            const report = (scrolled: boolean) => {
                Queue.offerUnsafe(queue, { id: findCurrentId(node, MutableRef.get(latestArgs)), scrolled });
            };
            node.ownerDocument.addEventListener('scrollend', () => report(true), { capture: true, signal });
            yield* changes.pipe(
                Stream.runForEach((nextArgs) =>
                    Effect.sync(() => {
                        MutableRef.set(latestArgs, nextArgs);
                        report(false);
                    }),
                ),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    ).pipe(Stream.changesWith((one, other) => Equal.equals(one.id, other.id)));

const ScrollSpy = Object.assign(Mount.makeStream('ScrollSpy', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrollSpy };
