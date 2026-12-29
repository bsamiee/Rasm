import { Array, Cause, Effect, Exit, Queue, Scope } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const serverSession = Effect.fnUntraced(function* (subject: string) {
    const http = yield* HttpClient.HttpClient;
    const host = '127.0.0.1';
    const lines = yield* Queue.unbounded<string, Cause.Done>();
    const takeLines = Queue.clear(lines);
    const failure = (reason: string, left: readonly string[], cause: unknown = left) => new Cause.UnknownError(cause, [`${subject} ${reason}`, ...left].join('\n'));
    const finish = Effect.flatMap(takeLines, Array.match({ onEmpty: () => Effect.void, onNonEmpty: (left) => Effect.die(failure('wrote lines no test expects', left)) }));
    const scope = yield* Effect.acquireRelease(Scope.make(), (held, exit) => Effect.ensuring(Scope.close(held, exit), finish));
    yield* Scope.addFinalizer(scope, Queue.end(lines));
    const fail = Effect.fnUntraced(function* (reason: string, cause?: unknown) {
        const closed = yield* Effect.exit(Scope.close(scope, Exit.fail(cause ?? reason)));
        return yield* Effect.ensuring(Effect.fail(failure(reason, yield* takeLines, cause)), closed);
    }, Effect.uninterruptible);
    const connect = (port: number) => {
        const origin = `http://${host}:${port}`;
        return { origin, client: HttpClient.mapRequest(http, HttpClientRequest.prependUrl(origin)), takeLines };
    };
    return { host, scope, lines, fail, connect };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { serverSession };
