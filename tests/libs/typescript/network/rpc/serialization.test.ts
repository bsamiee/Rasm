import { assert, describe, it } from '@effect/vitest';
import { Serialization } from '@rasm/rpc/serialization';
import { Bytes, Cause, Effect, Option } from 'effect';
import { RpcSerialization } from 'effect/rpc';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Serialization.msgpack, () => {
    it.effect(
        'frames and decodes chunked MessagePack payloads and batches',
        Effect.fnUntraced(function* () {
            const codec = Serialization.msgpack();
            const parser = codec.makeUnsafe();
            const encoded = parser.encode([{ _tag: 'Request', id: '1', tag: 'ping', payload: { ok: true }, headers: [] }, { _tag: 'Ping' }]);
            assert.isTrue(encoded instanceof Uint8Array);
            const bytes = encoded instanceof Uint8Array ? encoded : new Uint8Array();
            const firstHalf = parser.decode(bytes.subarray(0, 5));
            const secondHalf = parser.decode(bytes.subarray(5));
            assert.deepStrictEqual(firstHalf, []);
            assert.strictEqual(secondHalf.length, 2);
            assert.deepStrictEqual(secondHalf[1], { _tag: 'Ping' });
            yield* Effect.void;
        }),
    );

    it.effect(
        'enforces maxFrameSize, rejects empty frames, and neutralizes MessagePack length bombs',
        Effect.fnUntraced(function* () {
            const codec = Serialization.msgpack({ maxFrameSize: 32 });
            const errors: unknown[] = [];
            const parser = codec.makeUnsafe({
                onDecodeError: (error) => {
                    errors.push(error);
                },
            });
            const oversized = new Uint8Array([0, 0, 0, 64, 1, 2, 3, 4]);
            assert.throws(() => {
                parser.decode(oversized);
            }, RpcSerialization.MaxBufferSizeExceeded);
            const emptyFrame = new Uint8Array([0, 0, 0, 0]);
            assert.deepStrictEqual(parser.decode(emptyFrame), []);
            assert.strictEqual(errors.length, 1);
            const bombBody = new Uint8Array([0xdd, 0x00, 0x10, 0x00, 0x00]);
            const bombFrame = Bytes.concat([new Uint8Array([0, 0, 0, bombBody.byteLength]), bombBody]);
            assert.deepStrictEqual(parser.decode(bombFrame), []);
            assert.strictEqual(errors.length, 2);
            yield* Effect.void;
        }),
    );
});

describe(Serialization.contentLength, () => {
    it.effect(
        'frames Content-Length JSON-RPC messages and blocks malformed or duplicate header smuggling',
        Effect.fnUntraced(function* () {
            const codec = Serialization.contentLength({ maxHeaderSize: 128, maxFrameSize: 1024 });
            const errors: unknown[] = [];
            const parser = codec.makeUnsafe({
                onDecodeError: (error) => {
                    errors.push(error);
                },
            });
            const encoded = parser.encode({ _tag: 'Request', id: 'req-1', tag: 'sum', payload: { a: 1, b: 2 }, headers: [] });
            assert.isTrue(encoded instanceof Uint8Array);
            const bytes = encoded instanceof Uint8Array ? encoded : new Uint8Array();
            const decoded = [...parser.decode(bytes.subarray(0, 12)), ...parser.decode(bytes.subarray(12))];
            assert.strictEqual(decoded.length, 1);
            const smuggled = ENCODER.encode('Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}');
            assert.throws(() => {
                parser.decode(smuggled);
            }, Cause.IllegalArgumentError);
            const badJson = ENCODER.encode('Content-Length: 3\r\n\r\n{{{');
            assert.deepStrictEqual(parser.decode(badJson), []);
            assert.strictEqual(errors.length, 1);
            assert.isTrue(errors[0] instanceof RpcSerialization.NdjsonDecodeError);
            yield* Effect.void;
        }),
    );
});

describe(Serialization.forContentType, () => {
    it.effect(
        'resolves serializers by content-type ignoring parameters and casing',
        Effect.fnUntraced(function* () {
            assert.isTrue(Option.isSome(Serialization.forContentType('APPLICATION/VND.EFFECT.RPC+MSGPACK; charset=utf-8')));
            assert.isTrue(Option.isSome(Serialization.forContentType('application/vscode-jsonrpc; charset=utf-8')));
            assert.isTrue(Option.isSome(Serialization.forContentType(RpcSerialization.ndjson.contentType)));
            assert.isTrue(Option.isSome(Serialization.forContentType('application/vnd.effect.rpc+schema-binary')));
            assert.isTrue(Option.isNone(Serialization.forContentType('text/plain')));
            yield* Effect.void;
        }),
    );
});
