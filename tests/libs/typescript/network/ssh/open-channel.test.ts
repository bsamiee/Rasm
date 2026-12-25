import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SshConnection } from '@rasm/ssh/connection';
import { SshError } from '@rasm/ssh/errors';
import { fakeControlMaster } from '@rasm/testing/fake-control-master';
import { Array, Bytes, Deferred, Effect, Exit, FileSystem, Option, Queue, Redacted, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const serveMaster = Effect.fnUntraced(function* (handlers: Parameters<typeof fakeControlMaster>[1], options: Partial<Parameters<typeof SshConnection.attach>[1]> = {}) {
    const control = `${yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped())}/control`;
    yield* fakeControlMaster(control, handlers);
    return SshConnection.attach(control, { name: 'master', ...options });
});

// --- [FIXTURES] ------------------------------------------------------------------------

const input = new TextEncoder().encode('0123456789abcdefGHIJKLMNOPQRSTUV');
const command = ChildProcess.make('any');

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('SshConnection over a scripted control master', (master) => {
    master.effect(
        'reads the output, errors, and signal exit of a command from frames split across writes',
        Effect.fnUntraced(function* () {
            const connection = yield* serveMaster({
                step: 3,
                request: (_, send) => {
                    send('success');
                    send('data', 'printed');
                    send('extendedData', 1, 'refused');
                    send('request', 'exit-signal', false, 'INT', false, '', '');
                    send('eof');
                },
            });
            const session = yield* connection.session(command);
            assert.deepStrictEqual(yield* Effect.all({ stdout: session.stdout.pipe(Stream.decodeText, Stream.mkString), stderr: session.stderr.pipe(Stream.decodeText, Stream.mkString), exit: session.exitStatus }, { concurrency: 'unbounded' }), {
                stdout: 'printed',
                stderr: 'refused',
                exit: { _tag: 'Signaled', signal: 'SIGINT' },
            });
        }),
    );

    master.effect(
        'refuses a command whose channel request the master fails',
        Effect.fnUntraced(function* () {
            const connection = yield* serveMaster({ request: (_, send) => send('failure') });
            const error = yield* Effect.flip(connection.session(command));
            assert.strictEqual(error._tag === 'SshError' && error.reason._tag, 'Refused');
        }),
    );

    master.effect(
        'asks the server for each variable first, and states in the command line only a plain one it refused',
        Effect.fnUntraced(function* () {
            const requests = yield* Queue.unbounded<readonly string[]>();
            const connection = yield* serveMaster({
                request: (message, send) => {
                    const name = message.readString();
                    message.readUint8();
                    const requestFields = name === 'env' ? [name, message.readString(), message.readString()] : [name, message.readString()];
                    Queue.offerUnsafe(requests, requestFields);
                    send(requestFields[1] === 'REFUSED' ? 'failure' : 'success');
                },
            });
            yield* connection.session(ChildProcess.make('any', [], { env: { 'GRANTED.NAME': 'kept off', REFUSED: 'shown', SECRET: Redacted.make('hidden') } }));
            const [grantedRequest, refusedRequest, secretRequest, exec] = yield* Queue.takeN(requests, 4);
            assert.deepStrictEqual(
                [grantedRequest, refusedRequest, secretRequest],
                [
                    ['env', 'GRANTED.NAME', 'kept off'],
                    ['env', 'REFUSED', 'shown'],
                    ['env', 'SECRET', 'hidden'],
                ],
            );
            assert.match(exec?.join(' ') ?? '', /^exec (?!.*(?:GRANTED|SECRET)).*export REFUSED=shown/sv);
        }),
    );

    master.effect.each([
        { label: 'a redacted variable', env: { SECRET: Redacted.make('hidden') }, refusedEnv: 'expose' },
        { label: 'a plain variable under a connection that exposes none', env: { SECRET: 'hidden' }, refusedEnv: 'fail' },
    ] as const)(
        'refuses a session by the name of $label the server refuses, and runs no command',
        Effect.fnUntraced(function* ({ env, refusedEnv }) {
            const requests = yield* Queue.unbounded<string>();
            const connection = yield* serveMaster(
                {
                    request: (message, send) => {
                        Queue.offerUnsafe(requests, message.readString());
                        send('failure');
                    },
                },
                { refusedEnv },
            );
            const error = yield* Effect.flip(connection.session(ChildProcess.make('any', [], { env })));
            assert.deepStrictEqual([error._tag === 'SshError' && error.reason, yield* Queue.takeAll(requests)], [{ _tag: 'Refused', detail: 'env SECRET' }, ['env']]);
        }),
    );

    master.effect.each([
        { at: 'env', lost: 'Unreachable', late: 'StartTimedOut' },
        { at: 'pty-req', lost: 'Unreachable', late: 'StartTimedOut' },
        { at: 'exec', lost: 'Disconnected', late: 'TimedOut' },
    ] as const)(
        'reports a connection lost or silent at $at as $lost and $late, so a caller knows which command never went out',
        Effect.fnUntraced(function* ({ at, lost, late }) {
            const stopping = (answer: 'close' | 'none') =>
                serveMaster({
                    request: (message, send) => {
                        const isReached = message.readString() === at;
                        const kinds = { close: ['close'], none: [] } as const;
                        (isReached ? kinds[answer] : (['success'] as const)).forEach((kind) => send(kind));
                    },
                });
            const withVariable = ChildProcess.make('any', [], { env: { GRANTED: 'yes' } });
            const dropped = yield* Effect.flatMap(stopping('close'), ({ session }) => Effect.flip(session(withVariable, { pty: {} })));
            const silent = yield* Effect.flatMap(stopping('none'), ({ run }) => Effect.flip(run(withVariable, { timeout: '2 seconds' }))).pipe(Effect.when(Effect.succeed(at !== 'pty-req')));
            assert.deepStrictEqual([dropped._tag === 'SshError' && dropped.reason._tag, Option.map(silent, (ended) => ended._tag === 'ProcessError' && ended.reason._tag)], [lost, at === 'pty-req' ? Option.none() : Option.some(late)]);
        }),
    );

    master.effect(
        'reports a command whose channel closes without an exit status as disconnected',
        Effect.fnUntraced(function* () {
            const connection = yield* serveMaster({
                request: (_, send) => {
                    send('success');
                    send('close');
                },
            });
            const { cause } = yield* Effect.flatMap(connection.session(command), ({ exitStatus }) => Effect.flip(exitStatus));
            assert.strictEqual(Schema.is(SshError)(cause) && cause.reason._tag, 'Disconnected');
        }),
    );

    master.effect(
        'holds the input past the window of the peer until the peer adjusts it, in packets no longer than the peer takes',
        Effect.fnUntraced(function* () {
            const received = yield* Queue.unbounded<Uint8Array>();
            const adjusting = yield* Deferred.make<() => void>();
            const connection = yield* serveMaster({
                open: (_, send) => {
                    send('confirm', 7, 16, 8);
                    Deferred.doneUnsafe(
                        adjusting,
                        Exit.succeed(() => send('windowAdjust', 16)),
                    );
                },
                data: (message) => {
                    Queue.offerUnsafe(received, message.readMpInt());
                },
            });
            yield* connection.session(ChildProcess.make('any', [], { stdin: Stream.make(input) }));
            const before = yield* Queue.takeN(received, 2);
            const early = yield* Queue.size(received);
            (yield* Deferred.await(adjusting))();
            const after = yield* Queue.takeN(received, 2);
            assert.deepStrictEqual([early, [...before, ...after].map(({ length }) => length), Bytes.concat([...before, ...after])], [0, [8, 8, 8, 8], input]);
        }),
    );

    master.effect(
        'fails a session whose peer grows its window past 2^32 - 1 bytes',
        Effect.fnUntraced(function* () {
            const connection = yield* serveMaster({
                request: (_, send) => {
                    send('success');
                    send('windowAdjust', 0xff_ff_ff_ff);
                },
            });
            const { cause } = yield* Effect.flatMap(connection.session(command), ({ exitStatus }) => Effect.flip(exitStatus));
            assert.deepStrictEqual(Schema.is(SshError)(cause) && cause.reason, { _tag: 'Protocol', detail: 'window overflow' });
        }),
    );

    master.effect(
        'returns window to the peer as it reads output past half the window it granted',
        Effect.fnUntraced(function* () {
            const part = new Uint8Array(64 * 1024).fill(0x61);
            const adjusted = yield* Deferred.make<number>();
            const connection = yield* serveMaster({
                request: (_, send) => {
                    send('success');
                    Array.makeBy(17, () => send('data', part));
                },
                windowAdjust: (message, send) => {
                    Deferred.doneUnsafe(adjusted, Exit.succeed(message.readUint32()));
                    send('request', 'exit-status', false, 0);
                    send('eof');
                },
            });
            const { stdout } = yield* connection.session(command);
            const read = yield* Stream.runFold(
                stdout,
                () => 0,
                (total, { length }) => total + length,
            );
            assert.deepStrictEqual([yield* Deferred.await(adjusted), read], [16 * part.length, 17 * part.length]);
        }),
    );
});
