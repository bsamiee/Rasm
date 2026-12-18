import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, readNxJsonFromDisk } from '@nx/devkit/internal';
import { Array, Cause, Deferred, Effect, Option, Ref, Result, Schema, Stream } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';
import { ChildProcess } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LISTENING = /Listening on https?:\/\/[^\s"'\\]+:(?<port>\d+)/v;

// --- [MODELS] --------------------------------------------------------------------------

const decodeRouted = Schema.decodeUnknownResult(Schema.Struct({ options: Schema.Struct({ outputPath: Schema.NonEmptyString }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const startApp = Effect.fnUntraced(function* ({ product, entry, readiness, env }: { readonly product: string; readonly entry: string; readonly readiness: string; readonly env: Readonly<Record<string, string>> }) {
    const candidates = Array.filterMap(readNxJsonFromDisk().plugins ?? [], (row) => Result.map(decodeRouted(row), ({ options }) => join(workspaceRoot, interpolate(options.outputPath, { projectName: product }), entry)));
    const script = yield* Array.findFirst(candidates, existsSync).pipe(Effect.fromOption(() => new Cause.UnknownError(candidates, `No built entry ${entry} found for ${product}`)));
    const tail = yield* Ref.make<readonly string[]>([]);
    const listening = yield* Deferred.make<string>();
    const server = yield* ChildProcess.make(execPath, [script], { env: { HOST: '127.0.0.1', PORT: '0', ...env }, extendEnv: true, stdout: 'pipe', stderr: 'pipe' });
    yield* Stream.merge(server.stdout, server.stderr).pipe(
        Stream.decodeText,
        Stream.splitLines,
        Stream.runForEach((line) =>
            Ref.update(tail, (lines) => [...lines, line].slice(-40)).pipe(
                Effect.andThen(
                    Option.fromNullishOr(LISTENING.exec(line)?.groups?.['port']).pipe(
                        Option.map((port) => Deferred.succeed(listening, `http://127.0.0.1:${port}`)),
                        Effect.transposeOption,
                    ),
                ),
            ),
        ),
        Effect.ignore,
        Effect.forkScoped,
    );
    const failed = (reason: string) =>
        tail.pipe(
            Ref.get,
            Effect.flatMap((lines) => Effect.fail(new Cause.UnknownError(lines, [`${product} ${reason}`, ...lines].join('\n')))),
        );
    const origin = yield* Deferred.await(listening).pipe(Effect.raceFirst(Effect.flatMap(server.exitCode, (code) => failed(`exits ${code} before it starts listening`))), Effect.timeoutOrElse({ duration: '20 seconds', orElse: () => failed('does not start listening within 20 seconds') }));
    const client = HttpClient.mapRequest(yield* HttpClient.HttpClient, HttpClientRequest.prependUrl(origin));
    yield* HttpClient.filterStatusOk(client).get(readiness);
    return { origin, client };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { startApp };
