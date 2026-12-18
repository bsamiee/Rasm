import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SshError } from '@rasm/ssh/errors';
import { Array, Bytes, Deferred, Effect, Fiber, Queue, Schema, Stream } from 'effect';
import { controlMaster } from '#/protocol/control-master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sent = new TextEncoder().encode('0123456789abcdefGHIJKLMNOPQRSTUV');

// --- [OPERATIONS] ----------------------------------------------------------------------

const windowed = Effect.gen(function* () {
    const [received, adjustments] = yield* Effect.all([Queue.unbounded<Uint8Array>(), Queue.unbounded<number>()]);
    const { ssh, host } = yield* controlMaster({
        open: (send) =>
            Effect.andThen(
                send.channel('confirm', [0, 7, 16, 8]),
                Queue.take(adjustments).pipe(
                    Effect.flatMap((bytes) => send.channel('windowAdjust', [0, bytes])),
                    Effect.forever,
                    Effect.forkChild,
                ),
            ),
        request: (_, send) => send.channel('success', [0]),
        data: (chunk) => Queue.offer(received, chunk),
    });
    return { session: yield* ssh.exec(host, ['window'], { stdin: 'pipe' }), received, adjustments };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('Mux', (mux) => {
    mux.effect(
        'reads the output, errors, and signal exit of a command from frames split across writes',
        Effect.fnUntraced(function* () {
            const { ssh, host } = yield* controlMaster({
                open: (send) => send.channel('confirm', [0, 7, 65_536, 32_768], 5),
                request: (_, send) =>
                    Effect.forEach(
                        [
                            ['success', [0]],
                            ['data', [0, 'printed']],
                            ['extendedData', [0, 1, 'refused']],
                            ['request', [0, 'exit-signal', false, 'INT', false, '', '']],
                            ['eof', [0]],
                        ] as const,
                        ([type, fields]) => send.channel(type, fields, 3),
                        { discard: true },
                    ),
            });
            const session = yield* ssh.exec(host, ['split']);
            assert.deepStrictEqual(yield* Effect.all({ stdout: session.stdout.pipe(Stream.decodeText, Stream.mkString), stderr: session.stderr.pipe(Stream.decodeText, Stream.mkString), exit: session.exit }, { concurrency: 'unbounded' }), {
                stdout: 'printed',
                stderr: 'refused',
                exit: { _tag: 'Signaled', signal: 'SIGINT' },
            });
        }),
    );

    mux.effect(
        'refuses a command whose channel request the master fails',
        Effect.fnUntraced(function* () {
            const { ssh, host } = yield* controlMaster({ open: (send) => send.channel('confirm', [0, 7, 65_536, 32_768]), request: (_, send) => send.channel('failure', [0]) });
            const refused = yield* Effect.flip(ssh.exec(host, ['refused']));
            assert.strictEqual(Schema.is(SshError)(refused) && refused.reason._tag, 'Refused');
        }),
    );

    mux.effect(
        'holds the input past the window of the peer until the peer adjusts it',
        Effect.fnUntraced(function* () {
            const { session, received, adjustments } = yield* windowed;
            const writing = yield* Effect.forkChild(session.write(sent));
            const before = Bytes.concat(yield* Queue.takeN(received, 2));
            yield* Queue.offer(adjustments, 16);
            const after = Bytes.concat(yield* Queue.takeN(received, 2));
            yield* Fiber.join(writing);
            assert.deepStrictEqual([before, after], [sent.subarray(0, 16), sent.subarray(16)]);
        }),
    );

    mux.effect(
        'fails a session whose peer grows its window past 2^32 - 1 bytes',
        Effect.fnUntraced(function* () {
            const { session, adjustments } = yield* windowed;
            yield* Queue.offerAll(adjustments, [0xff_ff_ff_ff, 1]);
            const failed = yield* Effect.flip(session.exit);
            assert.deepStrictEqual(Schema.is(SshError)(failed) && failed.reason, { _tag: 'Protocol', detail: 'window overflow' });
        }),
    );

    mux.effect(
        'returns window to the peer as it reads output past the window it granted',
        Effect.fnUntraced(function* () {
            const adjusted = yield* Deferred.make<number>();
            const part = new Uint8Array(64 * 1024).fill(0x61);
            const { ssh, host } = yield* controlMaster({
                open: (send) => send.channel('confirm', [0, 7, 65_536, 32_768]),
                request: (_, send) =>
                    Effect.andThen(
                        send.channel('success', [0]),
                        Effect.forEach(
                            Array.makeBy(17, () => part),
                            (chunk) => send.channel('data', [0, chunk]),
                            { discard: true },
                        ),
                    ),
                windowAdjust: (bytes, send) => Deferred.succeed(adjusted, bytes).pipe(Effect.andThen(send.channel('request', [0, 'exit-status', false, 0])), Effect.andThen(send.channel('eof', [0]))),
            });
            const session = yield* ssh.exec(host, ['credited']);
            const [credited, read] = yield* Effect.all(
                [
                    Deferred.await(adjusted),
                    session.stdout.pipe(
                        Stream.runFold(
                            () => 0,
                            (total, chunk) => total + chunk.length,
                        ),
                    ),
                ],
                { concurrency: 'unbounded' },
            );
            assert.deepStrictEqual([credited > 0, read], [true, 17 * 64 * 1024]);
        }),
    );
});
