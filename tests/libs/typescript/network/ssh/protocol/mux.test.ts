import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SshError } from '@rasm/ssh/errors';
import { Array, Bytes, Deferred, Effect, Exit, Fiber, Option, Queue, Schema, Stream } from 'effect';
import { MuxPeer } from '#/protocol/mux-peer';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('mux protocol state machine (in-process Unix socket)', (methods) => {
    methods.effect(
        'reassembles fragmented mux/channel frames, parses exit-signal as Signaled, and rejects refused channel requests',
        Effect.fnUntraced(function* () {
            const { ssh, host } = yield* MuxPeer.serve({
                onOpen: ({ sendFragmented }) => {
                    sendFragmented(MuxPeer.channelFrame(MuxPeer.wire.confirm, 0, MuxPeer.u32(7), MuxPeer.u32(65_536), MuxPeer.u32(32_768)), 5);
                },
                onRequest: ({ command }, { sendFragmented }) => {
                    const rejected = command.includes('refuse-me');
                    const frames = rejected
                        ? [MuxPeer.channelFrame(MuxPeer.wire.failure, 0)]
                        : [
                              MuxPeer.channelFrame(MuxPeer.wire.success, 0),
                              MuxPeer.channelFrame(MuxPeer.wire.data, 0, MuxPeer.str('frag-stdout')),
                              MuxPeer.channelFrame(MuxPeer.wire.extendedData, 0, MuxPeer.u32(1), MuxPeer.str('frag-stderr')),
                              MuxPeer.channelFrame(MuxPeer.wire.request, 0, MuxPeer.str('exit-signal'), Uint8Array.of(0), MuxPeer.str('INT'), Uint8Array.of(0), MuxPeer.str(''), MuxPeer.str('')),
                              MuxPeer.channelFrame(MuxPeer.wire.eof, 0),
                          ];
                    frames.forEach((payload) => sendFragmented(payload, 3));
                },
            });
            assert.deepStrictEqual(yield* ssh.status(host), Option.some(4242));
            const session = yield* ssh.exec(host, ['ok']);
            const [stdout, stderr, exit] = yield* Effect.all([session.stdout.pipe(Stream.decodeText, Stream.mkString), session.stderr.pipe(Stream.decodeText, Stream.mkString), session.exit], { concurrency: 'unbounded' });
            const refused = yield* Effect.flip(ssh.exec(host, ['refuse-me']));
            assert.deepStrictEqual({ stdout, stderr, exit }, { stdout: 'frag-stdout', stderr: 'frag-stderr', exit: { _tag: 'Signaled', signal: 'SIGINT' } });
            assert.isTrue(Schema.is(SshError)(refused) && refused.reason._tag === 'Refused');
        }),
    );

    methods.effect(
        'blocks transmit when remote window hits zero, resumes on WindowAdjust, and fails with Protocol on window overflow',
        Effect.fnUntraced(function* () {
            const chunks = yield* Queue.unbounded<Uint8Array>();
            const senderReady = Deferred.makeUnsafe<MuxPeer>();
            const { ssh, host } = yield* MuxPeer.serve({
                onOpen: (sender) => {
                    Deferred.doneUnsafe(senderReady, Exit.succeed(sender));
                    sender.send(MuxPeer.channelFrame(MuxPeer.wire.confirm, 0, MuxPeer.u32(7), MuxPeer.u32(16), MuxPeer.u32(8)));
                },
                onRequest: (_request, { send }) => {
                    send(MuxPeer.channelFrame(MuxPeer.wire.success, 0));
                },
                onData: (chunk) => {
                    Queue.offerUnsafe(chunks, chunk);
                },
            });
            const session = yield* ssh.exec(host, ['window-test'], { stdin: 'pipe' });
            const payload = MuxPeer.encoder.encode('0123456789abcdefGHIJKLMNOPQRSTUV');
            const writing = yield* Effect.forkChild(session.write(payload));
            const firstHalf = Bytes.concat([yield* Queue.take(chunks), yield* Queue.take(chunks)]);
            assert.strictEqual(MuxPeer.decoder.decode(firstHalf), '0123456789abcdef');
            const { send } = yield* Deferred.await(senderReady);
            send(MuxPeer.channelFrame(MuxPeer.wire.windowAdjust, 0, MuxPeer.u32(16)));
            const secondHalf = Bytes.concat([yield* Queue.take(chunks), yield* Queue.take(chunks)]);
            yield* Fiber.join(writing);
            assert.strictEqual(MuxPeer.decoder.decode(Bytes.concat([firstHalf, secondHalf])), '0123456789abcdefGHIJKLMNOPQRSTUV');
            send(MuxPeer.channelFrame(MuxPeer.wire.windowAdjust, 0, MuxPeer.u32(0xff_ff_ff_ff)));
            send(MuxPeer.channelFrame(MuxPeer.wire.windowAdjust, 0, MuxPeer.u32(1)));
            const overflowed = yield* Effect.flip(session.exit);
            assert.isTrue(Schema.is(SshError)(overflowed) && overflowed.reason._tag === 'Protocol' && overflowed.reason.detail === 'window overflow');
        }),
    );

    methods.effect(
        'emits SSH_MSG_CHANNEL_WINDOW_ADJUST back to the peer once stdout consumption crosses half-window',
        Effect.fnUntraced(function* () {
            const adjusted = Deferred.makeUnsafe<number>();
            const chunk = new Uint8Array(64 * 1024).fill(0x61);
            const { ssh, host } = yield* MuxPeer.serve({
                onOpen: ({ send }) => {
                    send(MuxPeer.channelFrame(MuxPeer.wire.confirm, 0, MuxPeer.u32(7), MuxPeer.u32(65_536), MuxPeer.u32(32_768)));
                },
                onRequest: (_request, { send }) => {
                    send(MuxPeer.channelFrame(MuxPeer.wire.success, 0));
                    Array.makeBy(17, () => chunk).forEach((part) => {
                        send(MuxPeer.channelFrame(MuxPeer.wire.data, 0, MuxPeer.blob(part)));
                    });
                },
                onWindowAdjust: (bytes, { send }) => {
                    Deferred.doneUnsafe(adjusted, Exit.succeed(bytes));
                    send(MuxPeer.channelFrame(MuxPeer.wire.request, 0, MuxPeer.str('exit-status'), Uint8Array.of(0), MuxPeer.u32(0)));
                    send(MuxPeer.channelFrame(MuxPeer.wire.eof, 0));
                },
            });
            const session = yield* ssh.exec(host, ['credit-test']);
            const [credited, totalBytes] = yield* Effect.all(
                [
                    Deferred.await(adjusted),
                    session.stdout.pipe(
                        Stream.runFold(
                            () => 0,
                            (sum, part) => sum + part.length,
                        ),
                    ),
                ],
                { concurrency: 'unbounded' },
            );
            assert.isAtLeast(credited, 1024 * 1024);
            assert.strictEqual(totalBytes, 17 * 64 * 1024);
        }),
    );
});
