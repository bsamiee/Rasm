import { BoundSocket } from 'node:net';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, readNxJsonFromDisk } from '@nx/devkit/internal';
import { Array, Cause, Deferred, Duration, Effect, Exit, Layer, Option, Ref, Schedule, Schema, Scope, Stream } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';
import { ChildProcess } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

const Routed = Schema.Struct({ plugin: Schema.Literal('@rasm/nx-vite'), options: Schema.Struct({ outputPath: Schema.NonEmptyString }) });
const Port = Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Port.check(Schema.isGreaterThan(0))));

// --- [SERVICES] ------------------------------------------------------------------------

const Served = {
    platform: Layer.merge(layerNodeHttpOptions({ keepAlive: true }), layer),
    start: Effect.fnUntraced(function* ({ product, entry, readiness, env, timeout = '30 seconds' }: { readonly product: string; readonly entry: string; readonly readiness: string; readonly env: Readonly<Record<string, string>>; readonly timeout?: Duration.Input }) {
        const [client, bundle] = yield* Effect.all([
            HttpClient.HttpClient,
            Array.findFirst(readNxJsonFromDisk().plugins ?? [], (row) => Schema.decodeUnknownOption(Routed)(row)).pipe(
                Option.map(({ options }) => join(workspaceRoot, interpolate(options.outputPath, { projectName: product }))),
                Effect.fromOption(() => new Cause.UnknownError(product, `nx.json states no Vite outputPath to run ${product} from`)),
            ),
        ]);
        const limit = Option.getOrElse(Duration.fromInput(timeout), () => Duration.seconds(30));
        const configured = Option.fromUndefinedOr(env['PORT']);
        const parent = yield* Effect.scope;
        const boot = Effect.gen(function* () {
            const portEnv = Option.getOrElse(configured, () => {
                using socket = new BoundSocket({ host: '127.0.0.1' });
                return String(socket.address().port);
            });
            const tail = yield* Ref.make<readonly string[]>([]);
            const listening = yield* Deferred.make<number>();
            const server = yield* ChildProcess.make(execPath, [join(bundle, entry)], {
                env: { HOST: '127.0.0.1', PORT: portEnv, ...env },
                extendEnv: true,
                stdout: 'pipe',
                stderr: 'pipe',
            });
            const observe = (stream: Stream.Stream<Uint8Array, unknown>) =>
                stream.pipe(
                    Stream.decodeText,
                    Stream.splitLines,
                    Stream.runForEach((line) =>
                        Ref.update(tail, (lines) => Array.append(lines, line).slice(-40)).pipe(
                            Effect.andThen(
                                Option.fromNullishOr(/Listening on https?:\/\/[^\s"'\\]+:(?<port>\d+)/u.exec(line)?.groups?.['port']).pipe(
                                    Option.flatMap(Schema.decodeUnknownOption(Port)),
                                    Option.map((port) => Deferred.succeed(listening, port)),
                                    Effect.transposeOption,
                                ),
                            ),
                        ),
                    ),
                    Effect.ignore,
                    Effect.forkScoped,
                );
            yield* observe(server.stderr);
            yield* observe(server.stdout);
            const formatTail = tail.pipe(
                Ref.get,
                Effect.map((lines) => (Array.isReadonlyArrayNonEmpty(lines) ? `\n${lines.join('\n')}` : '')),
            );
            const exited = server.exitCode.pipe(Effect.flatMap((code) => Effect.flatMap(formatTail, (logs) => Effect.fail(new Cause.UnknownError({ code, logs }, `${product} exits ${code} before it answers ${readiness}${logs}`)))));
            const port = yield* listening.pipe(
                Deferred.await,
                Effect.raceFirst(exited),
                Effect.timeoutOrElse({
                    duration: limit,
                    orElse: () => Effect.flatMap(formatTail, (logs) => Effect.fail(new Cause.TimeoutError(`${product} reported no listening port within ${Duration.format(limit)}${logs}`))),
                }),
            );
            const origin = `http://127.0.0.1:${port}`;
            const bound = HttpClient.mapRequest(client, HttpClientRequest.prependUrl(origin));
            yield* Effect.raceFirst(
                HttpClient.filterStatusOk(bound)
                    .get(readiness)
                    .pipe(Effect.retry(Schedule.spaced('100 millis'))),
                exited,
            ).pipe(
                Effect.timeoutOrElse({
                    duration: limit,
                    orElse: () => Effect.flatMap(formatTail, (logs) => Effect.fail(new Cause.TimeoutError(`${product} answers no ${readiness} at ${origin} within ${Duration.format(limit)}${logs}`))),
                }),
            );
            return { origin, port, client: bound };
        });
        const attempt = Effect.flatMap(Scope.fork(parent), (scope) =>
            boot.pipe(
                Scope.provide(scope),
                Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))),
            ),
        );
        return yield* Effect.retry(attempt, {
            times: 2,
            while: (error) => Option.isNone(configured) && Cause.isUnknownError(error) && error.message.includes('EADDRINUSE'),
        });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Served };
