import { Effect, Queue, type Record, Stream } from 'effect';
import { ObjectModelError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const listen = <Args extends readonly unknown[]>(subject: string, { add, remove }: Record.ReadonlyRecord<'add' | 'remove', (listener: (...args: Args) => void) => unknown>) =>
    Stream.callback<Args, ObjectModelError>((queue) => {
        const refused = ObjectModelError.refused(subject);
        const listener = (...args: Args): void => {
            Queue.offerUnsafe(queue, args);
        };
        return Effect.acquireRelease(Effect.tryPromise({ try: () => Promise.resolve(add(listener)), catch: refused }), () => Effect.orDie(Effect.tryPromise({ try: () => Promise.resolve(remove(listener)), catch: refused })));
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { listen };
