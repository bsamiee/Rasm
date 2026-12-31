import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import conformance from '@modelcontextprotocol/conformance/package.json' with { type: 'json' };
import { runProcess } from '@rasm/process/run';
import { Duration, Effect, FileSystem, Function, Path, Schema, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { SampleServer } from '#/sample-server';

// --- [VALUES] --------------------------------------------------------------------------

const CONFORMANCE = fileURLToPath(new URL(conformance.bin.conformance, import.meta.resolve('@modelcontextprotocol/conformance/package.json')));
const RUN = Duration.minutes(2);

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
            const [fs, path, { origin }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, SampleServer.listen]);
            const results = yield* fs.makeTempDirectoryScoped({ prefix: 'mcp-conformance-' });
            const { status, stdout, stderr } = yield* runProcess([execPath, CONFORMANCE, 'server', '--url', origin, '--scenario', scenario, '--output-dir', results], { cwd: results, timeout: RUN, accepts: Function.constTrue });
            const output = `${stdout}${stderr}`;
            const files = yield* fs.glob('**/checks.json', { root: results });
            const outcomes = (yield* Effect.forEach(files, (file) => Effect.flatMap(fs.readFileString(path.join(results, file)), decodeChecks))).flat();
            assert.include(outcomes.map(Struct.get('status')), 'SUCCESS', output);
            assert.deepStrictEqual({ status, failed: outcomes.filter((check) => check.status === 'FAILURE' || check.status === 'WARNING') }, { status: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }, failed: [] }, output);
        }, Effect.scoped),
        RUN.pipe(Duration.sum(Duration.seconds(30)), Duration.toMillis),
    );
});
