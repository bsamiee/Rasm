import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import conformance from '@modelcontextprotocol/conformance/package.json' with { type: 'json' };
import { Cause, Duration, Effect, FileSystem, Path, Schema, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { SampleServer } from '#/sample-server';

// --- [VALUES] --------------------------------------------------------------------------

const RUN = Duration.minutes(2);
const CONFORMANCE = fileURLToPath(new URL(conformance.bin.conformance, import.meta.resolve('@modelcontextprotocol/conformance/package.json')));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeChecks = Schema.decodeEffect(Schema.fromJsonString(Schema.NonEmptyArray(Schema.Struct({ id: Schema.NonEmptyString, status: Schema.Literals(['SUCCESS', 'FAILURE', 'WARNING', 'INFO']) }))));

// --- [FIXTURES] ------------------------------------------------------------------------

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

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('official conformance scenarios against the served endpoint', (methods) => {
    methods.effect.each(SCENARIOS)(
        '%s: every check of the scenario runs and passes',
        Effect.fnUntraced(function* (scenario) {
            const [fs, path, spawner, { origin }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner, SampleServer.listen]);
            const results = yield* fs.makeTempDirectoryScoped({ prefix: 'mcp-conformance-' });
            const run = yield* spawner.spawn(ChildProcess.make(execPath, [CONFORMANCE, 'server', '--url', origin, '--scenario', scenario, '--output-dir', results], { cwd: results }));
            const [output, code] = yield* Effect.all([run.all.pipe(Stream.decodeText, Stream.mkString), run.exitCode], { concurrency: 'unbounded' }).pipe(
                Effect.timeoutOrElse({ duration: RUN, orElse: () => Effect.fail(new Cause.UnknownError(scenario, `conformance ${scenario} exited with no code after ${Duration.format(RUN)}`)) }),
            );
            const files = yield* fs.glob('**/checks.json', { root: results });
            const checks = yield* Effect.forEach(files, (file) => Effect.flatMap(fs.readFileString(path.join(results, file)), decodeChecks));
            const outcomes = checks.flat();
            assert.include(
                outcomes.map(({ status }) => status),
                'SUCCESS',
                output,
            );
            assert.deepStrictEqual({ code, failed: outcomes.filter(({ status }) => status === 'FAILURE' || status === 'WARNING') }, { code: 0, failed: [] }, output);
        }, Effect.scoped),
        RUN.pipe(Duration.sum(Duration.seconds(30)), Duration.toMillis),
    );
});
