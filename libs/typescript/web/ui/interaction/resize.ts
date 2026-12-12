import { Effect, Queue, Schema, Stream } from 'effect';
import { resize } from 'motion-dom';

// --- [MODELS] --------------------------------------------------------------------------

class Size extends Schema.Opaque<Size>()(Schema.Struct({ width: Schema.Finite, height: Schema.Finite })) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Resize = {
    Size,
    observe: (node: Element): Stream.Stream<Size> =>
        Stream.callback<Size>((queue) =>
            Effect.acquireRelease(
                Effect.sync(() =>
                    resize(node, (_target, { width, height }) => {
                        Queue.offerUnsafe(queue, Size.make({ width, height }));
                    }),
                ),
                (stop) => Effect.sync(stop),
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Resize };
