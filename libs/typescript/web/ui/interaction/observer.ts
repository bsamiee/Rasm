import { Array, Function, Order, Predicate, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';

// --- [OPERATIONS] ----------------------------------------------------------------------

const minThreshold = (threshold: number | readonly number[] | undefined): number | undefined => {
    if (threshold === undefined || Predicate.isNumber(threshold)) {
        return threshold;
    }
    return Array.isReadonlyArrayNonEmpty(threshold) ? Array.min(threshold, Order.Number) : 0;
};

const observe = (
    node: Element,
    args: { readonly rootMargin?: string | undefined; readonly threshold?: number | readonly number[] | undefined; readonly once?: boolean | undefined },
    changes?: Stream.Stream<{ readonly rootMargin?: string | undefined; readonly threshold?: number | readonly number[] | undefined; readonly once?: boolean | undefined }>,
): Stream.Stream<boolean> =>
    (changes ?? Stream.succeed(args)).pipe(
        Stream.switchMap(({ rootMargin, threshold, once = false }) => {
            const stream = HtmlMount.onScreen(node, { rootMargin, threshold: minThreshold(threshold) });
            return once ? Stream.takeUntil(stream, Function.identity) : stream;
        }),
        Stream.changes,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const InView = Object.assign(
    Mount.makeStream(
        'InView',
        {
            args: {
                rootMargin: Schema.optional(Schema.String),
                threshold: Schema.optional(Schema.Union([Schema.Finite, Schema.Array(Schema.Finite)])),
                once: Schema.optional(Schema.Boolean),
            },
        },
        observe,
    ),
    { observe },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InView };
