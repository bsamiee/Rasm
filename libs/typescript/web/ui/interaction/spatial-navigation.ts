import { Array, Effect, Option, Order, Queue, Record, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { holdsModifier } from '#/interaction/modifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Move = (rects: readonly DOMRectReadOnly[], at: number, tolerance: number) => Option.Option<number>;

interface Candidate {
    readonly index: number;
    readonly offset: number;
    readonly aligned: boolean;
    readonly score: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const rows = { start: 'top', end: 'bottom' } as const;
const columns = { start: 'left', end: 'right' } as const;
const ranking: Order.Order<Candidate> = Order.Struct({ aligned: Order.flip(Order.Boolean), score: Order.Number, offset: Order.Number });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ahead =
    ({ near, far, sign, across }: { readonly near: 'top' | 'right' | 'bottom' | 'left'; readonly far: 'top' | 'right' | 'bottom' | 'left'; readonly sign: 1 | -1; readonly across: typeof rows | typeof columns }): Move =>
    (rects, at, tolerance) =>
        Array.get(rects, at).pipe(
            Option.map((current) =>
                rects.flatMap((rect, index): readonly Candidate[] => {
                    const gap = sign * (rect[near] - current[far]);
                    const offset = Math.abs(rect[across.start] + rect[across.end] - current[across.start] - current[across.end]) / 2;
                    const aligned = rect[across.start] < current[across.end] && rect[across.end] > current[across.start];
                    return index === at || gap < -tolerance ? [] : [{ index, offset, aligned, score: aligned ? gap : gap + 2 * offset }];
                }),
            ),
            Option.filter((candidates) => Array.isReadonlyArrayNonEmpty(candidates)),
            Option.map((candidates) => Array.min(candidates, ranking).index),
        );

const moves = {
    ArrowRight: ahead({ near: 'left', far: 'right', sign: 1, across: rows }),
    ArrowLeft: ahead({ near: 'right', far: 'left', sign: -1, across: rows }),
    ArrowDown: ahead({ near: 'top', far: 'bottom', sign: 1, across: columns }),
    ArrowUp: ahead({ near: 'bottom', far: 'top', sign: -1, across: columns }),
    Home: () => Option.some(0),
    End: (rects) => Option.some(rects.length - 1),
} as const satisfies Record.ReadonlyRecord<string, Move>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const SpatialNavigation = Mount.makeStream('SpatialNavigation', {}, (container: HTMLElement) =>
    Stream.callback<number>((queue) =>
        Effect.gen(function* () {
            const signal = yield* Effect.abortSignal;
            container.addEventListener(
                'keydown',
                (event) => {
                    const [origin] = event.composedPath();
                    const items = Array.fromIterable(container.querySelectorAll<HTMLElement>('[tabindex]')).filter((node) => node.checkVisibility());
                    Option.all({
                        move: Record.get<string, Move>(moves, event.key),
                        at: Array.findFirstIndex(items, (node) => node === origin),
                    }).pipe(
                        Option.filter(({ at }) => !(event.defaultPrevented || holdsModifier(event) || event.shiftKey || items[at]?.matches(':read-write, select, input[type="range"], [role="slider"]') === true)),
                        Option.flatMap(({ move, at }) =>
                            move(
                                items.map((node) => node.getBoundingClientRect()),
                                at,
                                1 / globalThis.devicePixelRatio,
                            ).pipe(Option.filter((index) => index !== at)),
                        ),
                        Option.flatMap((index) => Array.get(items, index)),
                        Option.match({
                            onNone: () => undefined,
                            onSome: (next) => {
                                event.preventDefault();
                                items.forEach((node) => node.setAttribute('tabindex', node === next ? '0' : '-1'));
                                next.focus({ preventScroll: true });
                                next.scrollIntoView({ block: 'nearest', inline: 'nearest' });
                                Queue.offerUnsafe(queue, items.indexOf(next));
                            },
                        }),
                    );
                },
                { signal },
            );
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpatialNavigation };
