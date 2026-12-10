import { createServer } from 'node:http';
import { layer as httpLayer } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { Context, Effect, Exit, Layer, Queue, Schema, Scope } from 'effect';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { NetAddress } from 'effect/net';
import type { TestProject } from 'vitest/node';
import { Sshd } from '#/sshd';

// --- [MODELS] --------------------------------------------------------------------------

const ExecBody = Schema.Struct({ words: Schema.Array(Schema.String) });
const ReleaseBody = Schema.Struct({ inside: Schema.Int });

// --- [COMPOSITION] ---------------------------------------------------------------------

const setup = async (project: TestProject) => {
    const scope = Scope.makeUnsafe();
    const provided = await Effect.gen(function* () {
        const { container, files, trusted, signer, spare, mappedPort } = yield* Sshd.boot;
        const freePorts = yield* Queue.bounded<number>(spare.length);
        yield* Queue.offerAll(freePorts, spare);
        const routes = Layer.mergeAll(
            HttpRouter.add(
                'POST',
                '/exec',
                Effect.gen(function* () {
                    const { words } = yield* HttpServerRequest.schemaBodyJson(ExecBody);
                    const result = yield* Effect.promise(() => container.exec([...words]));
                    return yield* HttpServerResponse.json({ exitCode: result.exitCode, stdout: result.stdout, output: result.output });
                }),
            ),
            HttpRouter.add(
                'POST',
                '/port/acquire',
                Effect.gen(function* () {
                    const taken = yield* Queue.take(freePorts);
                    return yield* HttpServerResponse.json(mappedPort(taken));
                }),
            ),
            HttpRouter.add(
                'POST',
                '/port/release',
                Effect.gen(function* () {
                    const { inside } = yield* HttpServerRequest.schemaBodyJson(ReleaseBody);
                    yield* Queue.offer(freePorts, inside);
                    return yield* HttpServerResponse.json({ ok: true });
                }),
            ),
        );
        const services = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(httpLayer(createServer, { port: 0, host: '127.0.0.1' })), Layer.build);
        const { address } = Context.get(services, HttpServer.HttpServer);
        const port = NetAddress.isInetAddress(address) ? address.port : 0;
        return {
            controlUrl: `http://127.0.0.1:${port}`,
            files,
            trusted,
            signer,
            name: container.getHostname(),
            served: mappedPort(22),
        };
    }).pipe(
        Scope.provide(scope),
        Effect.provide(layer),
        Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))),
        Effect.runPromise,
    );
    project.provide('sshd', provided);
    return () => Effect.runPromise(Scope.close(scope, Exit.void));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
