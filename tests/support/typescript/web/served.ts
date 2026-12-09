import { BoundSocket } from 'node:net';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { Cause, Duration, Effect, Layer, Option, Schedule } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';
import { ChildProcess } from 'effect/process';
import { Workspace } from '#/nx/workspace';

// --- [SERVICES] ------------------------------------------------------------------------

const Served = {
    platform: Layer.merge(layerNodeHttpOptions({ keepAlive: true }), layer),
    start: Effect.fnUntraced(function* ({ product, entry, readiness, env, timeout = '30 seconds' }: { readonly product: string; readonly entry: string; readonly readiness: string; readonly env: Readonly<Record<string, string>>; readonly timeout?: Duration.Input }) {
        const [client, bundle] = yield* Effect.all([HttpClient.HttpClient, Effect.fromOption(Workspace.outputPath('@rasm/nx-vite', product), () => new Cause.UnknownError(product, `nx.json states no Vite outputPath to run ${product} from`))]);
        const port = yield* Effect.sync(() => {
            using socket = new BoundSocket({ host: '127.0.0.1' });
            return socket.address().port;
        });
        const origin = `http://127.0.0.1:${port}`;
        const server = yield* ChildProcess.make(execPath, [join(bundle, entry)], {
            env: { PORT: `${port}`, ...env },
            extendEnv: true,
            stdout: 'ignore',
            stderr: 'ignore',
        });
        const bound = HttpClient.mapRequest(client, HttpClientRequest.prependUrl(origin));
        const probe = Effect.timeout(HttpClient.filterStatusOk(bound).get(readiness), '1 second').pipe(Effect.retry({ schedule: Schedule.spaced('100 millis') }));
        const exited = Effect.flatMap(server.exitCode, (code) => new Cause.UnknownError(code, `${product} exits ${code} before it answers ${readiness}`));
        const limit = Option.getOrElse(Duration.fromInput(timeout), () => Duration.seconds(30));
        yield* Effect.raceFirst(probe, exited).pipe(
            Effect.timeoutOrElse({
                duration: limit,
                orElse: () => new Cause.TimeoutError(`${product} answers no ${readiness} at ${origin} within ${Duration.format(limit)}`),
            }),
        );
        return { origin, port, client: bound };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Served };
