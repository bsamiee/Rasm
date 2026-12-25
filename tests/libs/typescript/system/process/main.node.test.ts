import { userInfo } from 'node:os';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, layer as suite } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { Effect, Function, Schema, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePrinted = Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const PROGRAM = [fileURLToPath(new URL('print-settings.ts', import.meta.url))];
const ENV = { INGEST_HOST: 'prefixed', HOST: 'plain', PORT: 'plain', REGION: 'plain', HOME: undefined };

// --- [TESTS] ---------------------------------------------------------------------------

suite(layer, { excludeTestServices: true })('main', (it) => {
    it.effect(
        'reads a setting from its prefixed variable, then the given providers, then the plain variable and the home of the user, and exits with 0 once a signal ends it',
        Effect.fnUntraced(function* () {
            const child = yield* ChildProcess.make(process.execPath, PROGRAM, { env: { ...ENV, FAILS: 'false' }, extendEnv: true, stdin: 'ignore', stderr: 'inherit' });
            const printed = yield* child.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.take(1), Stream.mkString);
            assert.deepStrictEqual(yield* decodePrinted(printed), { host: 'prefixed', port: 'given', region: 'plain', home: userInfo().homedir });
            yield* Effect.sync(() => process.kill(child.pid, 'SIGTERM'));
            assert.deepStrictEqual(yield* child.exitStatus, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) });
        }),
    );

    it.effect(
        'exits with 1 where the program fails',
        Effect.fnUntraced(function* () {
            const { status } = yield* runProcess([process.execPath, ...PROGRAM], { env: { ...ENV, FAILS: 'true' }, accepts: Function.constTrue });
            assert.deepStrictEqual(status, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(1) });
        }),
    );
});
