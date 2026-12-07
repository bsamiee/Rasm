import { Array, Effect, Order, Predicate, Queue, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';

// --- [MODELS] --------------------------------------------------------------------------

const InViewArgs = Schema.Struct({
    rootMargin: Schema.optional(Schema.String),
    threshold: Schema.optional(Schema.Union([Schema.Finite, Schema.Array(Schema.Finite)])),
    once: Schema.optional(Schema.Boolean),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const minimumThreshold = (threshold: number | readonly number[]): number => {
    if (Predicate.isNumber(threshold)) {
        return threshold;
    }
    return Array.isReadonlyArrayNonEmpty(threshold) ? Array.min(threshold, Order.Number) : 0;
};

const disconnectObserver = (observer: IntersectionObserver) => Effect.sync(() => observer.disconnect());

const observeWith = (node: Element, { rootMargin = '0px', threshold = 0, once = false }: typeof InViewArgs.Type): Stream.Stream<boolean> => {
    if (!once && Predicate.isNumber(threshold)) {
        return HtmlMount.onScreen(node, { rootMargin, threshold });
    }
    const minThreshold = minimumThreshold(threshold);
    return Stream.callback<boolean>((queue) => {
        const Observer = node.ownerDocument.defaultView?.IntersectionObserver;
        if (Observer === undefined) {
            Queue.offerUnsafe(queue, true);
            Queue.endUnsafe(queue);
            return Effect.void;
        }
        return Effect.acquireRelease(
            Effect.sync(() => {
                const observer = new Observer(
                    (entries) => {
                        for (const entry of entries) {
                            const visible = entry.isIntersecting && entry.intersectionRatio >= minThreshold;
                            Queue.offerUnsafe(queue, visible);
                            if (once && visible) {
                                observer.disconnect();
                                Queue.endUnsafe(queue);
                            }
                        }
                    },
                    { rootMargin, threshold: Predicate.isNumber(threshold) ? threshold : [...threshold] },
                );
                observer.observe(node);
                return observer;
            }),
            disconnectObserver,
        );
    });
};

const observeInView = (node: Element, args: typeof InViewArgs.Type, changes?: Stream.Stream<typeof InViewArgs.Type>): Stream.Stream<boolean> =>
    (changes ?? Stream.succeed(args)).pipe(
        Stream.switchMap((next) => observeWith(node, next)),
        Stream.changes,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const InView = Mount.makeStream('InView', { args: InViewArgs }, observeInView);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InView, InViewArgs, observeInView };
