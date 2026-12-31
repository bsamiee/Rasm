import { userInfo } from 'node:os';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { nodeConfigProvider } from '@rasm/process/config-provider.node';
import { runProcess } from '@rasm/process/run';
import { Config, Effect, Function, Schema, Sink, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const ENV = { INGEST_HOST: 'prefixed', HOST: 'plain', PORT: '9000', REGION_NAME: 'plain', regionName: 'literal', literalName: 'literal' };
const PROGRAM = [process.execPath, fileURLToPath(new URL('print-settings.ts', import.meta.url))] as const;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { preserveEmptyStrings: true, expected: '' },
    { preserveEmptyStrings: false, expected: 'default' },
])(
    'reads the supplied environment with preserveEmptyStrings set to $preserveEmptyStrings',
    Effect.fnUntraced(function* ({ preserveEmptyStrings, expected }) {
        const provider = nodeConfigProvider({ name: 'ingest', env: { INGEST_HOST: '', HOST: 'default' }, preserveEmptyStrings });
        assert.strictEqual(yield* Config.String('host').parse(provider), expected);
    }),
);

it.layer(layer, { excludeTestServices: true })('main', (suite) => {
    suite.effect.each([{ signal: 'SIGINT' }, { signal: 'SIGTERM' }] as const)(
        'starts with ordered settings, releases its scope on $signal and exits successfully',
        Effect.fnUntraced(function* ({ signal }) {
            const child = yield* ChildProcess.make(PROGRAM[0], PROGRAM.slice(1), { env: ENV, extendEnv: false, stdin: 'ignore', stderr: 'inherit' });
            const [ready, rest] = yield* child.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.peel(Sink.head<string>()), Effect.timeout('5 seconds'));
            const settings = yield* Effect.flatMap(Effect.fromOption(ready), Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown)));
            const home = userInfo().homedir;
            assert.deepStrictEqual(settings, { host: 'prefixed', port: 4100, regionName: 'plain', literalName: 'literal', home, profile: home });
            const [status, lines] = yield* Effect.all([child.exitStatus, Stream.runCollect(rest), child.kill({ killSignal: signal })], { concurrency: 'unbounded' }).pipe(Effect.timeout('5 seconds'));
            assert.deepStrictEqual(status, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) });
            assert.deepStrictEqual(lines, ['released']);
        }),
    );

    suite.effect.each([
        { name: 'a failed program', env: { FAIL: 'true' }, expected: 23 },
        { name: 'an interruption with an explicit exit code', env: { INTERRUPT_EXIT_CODE: '17' }, expected: 17 },
        { name: 'an invalid prefixed setting despite a valid supplied default', env: { INGEST_PORT: 'invalid' }, expected: 1 },
    ])(
        'reports the failure exit code for $name',
        Effect.fnUntraced(function* ({ env, expected }) {
            const { status } = yield* runProcess(PROGRAM, { env: { ...ENV, ...env }, extendEnv: false, accepts: Function.constTrue, timeout: '5 seconds' });
            assert.deepStrictEqual(status, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(expected) });
        }),
    );
});
