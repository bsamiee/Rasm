import { join } from 'node:path';
import { execPath } from 'node:process';
import { Cause, Effect, Fiber, Predicate, Queue, Ref, Schedule, Schema, Scope, Stream, String } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';
import { ChildProcess } from 'effect/process';
import { collectLines } from '#/server/collect-lines';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePort = Schema.decodeEffect(Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Port)));

const startApp = Effect.fnUntraced(function* ({ outDir, bundle, env }: { readonly outDir: string; readonly bundle: { readonly environment: string; readonly entry: string }; readonly env: Readonly<Record<string, string>> }) {
    const entry = join(outDir, bundle.environment, `${bundle.entry}.js`);
    const { scope, lines, takeLines, fail } = yield* collectLines(entry);
    const forceKillAfter = '5 seconds';
    const server = yield* ChildProcess.make(execPath, ['--import', import.meta.resolve('#/server/report-address'), entry], { env: { HOST: '127.0.0.1', PORT: '0', ...env }, stdin: 'ignore', additionalFds: { fd3: { type: 'output' } }, forceKillAfter }).pipe(
        Effect.tap((child) => {
            const output = [child.stdout, child.stderr].map((stream) => stream.pipe(Stream.decodeText, Stream.splitLines));
            return Effect.acquireRelease(
                Stream.mergeAll(output, { concurrency: 'unbounded' }).pipe(
                    Stream.filter(String.isNonEmpty),
                    Stream.runForEachArray((batch) => Queue.offerAll(lines, batch)),
                    Effect.forkScoped({ startImmediately: true }),
                ),
                (reader) => child.kill({ forceKillAfter }).pipe(Effect.ignore, Effect.andThen(Effect.timeoutOption(Fiber.await(reader), '1 second'))),
            );
        }),
        Scope.provide(scope),
        Effect.uninterruptible,
    );
    const port = yield* server.getOutputFd(3).pipe(
        Stream.decodeText,
        Stream.mkString,
        Effect.catch((error) => fail('could not report its address', error)),
        Effect.filterOrElse(String.isNonEmpty, () => fail('ends before it listens')),
        Effect.flatMap((address) => decodePort(address).pipe(Effect.catch((error) => fail('reported an invalid port', error)))),
    );
    const origin = `http://127.0.0.1:${port}`;
    const client = HttpClient.mapRequest(yield* HttpClient.HttpClient, HttpClientRequest.prependUrl(origin));
    const timeout = '10 seconds';
    const unavailable = yield* Ref.make<string | undefined>(undefined);
    yield* HttpClient.withScope(client)
        .get('/')
        .pipe(
            Effect.flatMap(({ status, text }) => (status === 503 ? Effect.tap(text, (body) => Ref.set(unavailable, body)) : Effect.undefined)),
            Effect.scoped,
            Effect.repeat({ until: Predicate.isUndefined, schedule: Schedule.spaced('10 millis') }),
            Effect.timeout(timeout),
            Effect.catch((error) => Effect.flatMap(Ref.get(unavailable), (body) => fail(Cause.isTimeoutError(error) && body !== undefined ? `answers 503 for ${timeout}: ${body}` : 'could not answer the first request', error))),
        );
    return { origin, client, takeLines };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { startApp };
