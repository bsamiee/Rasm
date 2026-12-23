import { Effect, Queue, Schema, Stream } from 'effect';
import { resize } from 'motion-dom';

// --- [TYPES] ---------------------------------------------------------------------------

const Size = Schema.Struct({ width: Schema.Finite, height: Schema.Finite });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Resize = {
    Size,
    observe: (node: Element): Stream.Stream<typeof Size.Type> =>
        Stream.callback<typeof Size.Type>((queue) =>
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
