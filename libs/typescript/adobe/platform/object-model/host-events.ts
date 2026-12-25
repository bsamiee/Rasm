import { Effect, Queue, type Record, Stream } from 'effect';
import { ObjectModelError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostEvents = <Args extends readonly unknown[]>(subject: string, { add, remove }: Record.ReadonlyRecord<'add' | 'remove', (listener: (...args: Args) => void) => unknown>) =>
    Stream.callback<Args, ObjectModelError>((queue) => {
        const refusal = ObjectModelError.refused(subject);
        const listener = (...args: Args): void => {
            Queue.offerUnsafe(queue, args);
        };
        return Effect.acquireRelease(Effect.tryPromise({ try: () => Promise.resolve(add(listener)), catch: refusal }), () => Effect.orDie(Effect.tryPromise({ try: () => Promise.resolve(remove(listener)), catch: refusal })));
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { hostEvents };
