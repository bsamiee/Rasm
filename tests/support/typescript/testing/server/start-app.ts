import { join } from 'node:path';
import { execPath } from 'node:process';
import { Effect, Queue, Schedule, Schema, Stream, String } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';
import { ChildProcess } from 'effect/process';
import { collectLines } from '#/server/collect-lines';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePort = Schema.decodeEffect(Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Port)));

const startApp = Effect.fnUntraced(function* ({ outDir, bundle, env }: { readonly outDir: string; readonly bundle: { readonly environment: string; readonly entry: string }; readonly env: Readonly<Record<string, string>> }) {
    const entry = join(outDir, bundle.environment, `${bundle.entry}.js`);
    const { lines, failure } = yield* collectLines(entry);
    const server = yield* ChildProcess.make(execPath, ['--import', import.meta.resolve('#/server/report-address'), entry], { env: { HOST: '127.0.0.1', PORT: '0', ...env }, stdin: 'ignore', additionalFds: { fd3: { type: 'output' } } }).pipe(Effect.onError(() => Queue.end(lines)));
    yield* server.all.pipe(
        Stream.decodeText,
        Stream.splitLines,
        Stream.filter(String.isNonEmpty),
        Stream.runForEach((line) => Queue.offer(lines, line)),
        Effect.ignore,
        Effect.ensuring(Queue.end(lines)),
        Effect.forkDetach,
    );
    const port = yield* server.getOutputFd(3).pipe(
        Stream.decodeText,
        Stream.runHead,
        Effect.flatMap(Effect.fromOption),
        Effect.catch(() => Effect.flatMap(Queue.collect(lines), (left) => Effect.fail(failure('ends before it listens', left)))),
        Effect.flatMap(decodePort),
    );
    const origin = `http://127.0.0.1:${port}`;
    const client = HttpClient.mapRequest(yield* HttpClient.HttpClient, HttpClientRequest.prependUrl(origin));
    const takeLines = Queue.clear(lines);
    yield* client.get('/').pipe(
        Effect.repeat({ until: ({ status }) => status !== 503, schedule: Schedule.upTo(Schedule.spaced('10 millis'), { duration: '10 seconds' }) }),
        Effect.filterOrElse(
            ({ status }) => status !== 503,
            ({ text }) => Effect.flatMap(Effect.all([text, takeLines]), ([body, left]) => Effect.fail(failure(`answers 503 for 10 seconds: ${body}`, left))),
        ),
    );
    return { origin, client, takeLines };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { startApp };
