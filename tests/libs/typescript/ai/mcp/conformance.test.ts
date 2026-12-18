import { createServer } from 'node:http';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layerServer } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import conformance from '@modelcontextprotocol/conformance/package.json' with { type: 'json' };
import { Cause, Context, Duration, Effect, FileSystem, Layer, Path, Schema, Stream } from 'effect';
import { HttpRouter, HttpServer } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Fixtures } from '#/conformance-server';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCENARIOS = [
    'server-initialize',
    'server-session-lifecycle',
    'tools-list',
    'tools-call-simple-text',
    'tools-call-image',
    'tools-call-embedded-resource',
    'tools-call-mixed-content',
    'tools-call-error',
    'tools-call-with-progress',
    'resources-list',
    'resources-read-text',
    'resources-read-binary',
    'resources-templates-read',
    'sep-2164-resource-not-found',
    'dns-rebinding-protection',
    'http-header-validation',
] as const;
const RUN = Duration.minutes(2);
const CONFORMANCE = fileURLToPath(new URL(conformance.bin.conformance, import.meta.resolve('@modelcontextprotocol/conformance/package.json')));

// --- [MODELS] --------------------------------------------------------------------------

const Checks = Schema.Struct({ id: Schema.String }).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const endpoint = Effect.gen(function* () {
    const listening = Context.get(yield* Layer.build(layerServer(createServer, { host: '127.0.0.1', port: 0 })), HttpServer.HttpServer);
    const url = HttpServer.formatAddress(listening.address);
    const handler = yield* HttpRouter.toHttpEffect((yield* Fixtures.hosted(new URL(url).host)).layer);
    yield* handler.pipe(HttpServer.serve(), Layer.build, Effect.provideService(HttpServer.HttpServer, listening));
    return url;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('official conformance scenarios against the served endpoint', (methods) => {
    methods.effect.each(SCENARIOS)(
        '%s: every check of the scenario runs and passes',
        Effect.fnUntraced(function* (scenario) {
            const [fs, path, spawner, url] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner, endpoint]);
            const results = yield* fs.makeTempDirectoryScoped({ prefix: 'mcp-conformance-' });
            const run = yield* spawner.spawn(ChildProcess.make(execPath, [CONFORMANCE, 'server', '--url', url, '--scenario', scenario, '--output-dir', results], { cwd: results }));
            const [output, code] = yield* Effect.all([run.all.pipe(Stream.decodeText, Stream.mkString), run.exitCode], { concurrency: 'unbounded' }).pipe(
                Effect.timeoutOrElse({ duration: RUN, orElse: () => Effect.fail(new Cause.UnknownError(scenario, `conformance ${scenario} exited with no code after ${Duration.format(RUN)}`)) }),
            );
            const files = (yield* fs.readDirectory(results, { recursive: true })).filter((file) => path.basename(file) === 'checks.json');
            const checks = yield* Effect.forEach(files, (file) => Effect.flatMap(fs.readFileString(path.join(results, file)), Schema.decodeEffect(Checks)));
            assert.deepStrictEqual({ code, ran: checks.flat().length > 0 }, { code: 0, ran: true }, output);
        }, Effect.scoped),
    );
});
