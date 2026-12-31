import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { UxpHost } from '@rasm/uxp/host';
import { SecureStorage } from '@rasm/uxp/secure-storage';
import { Effect, Layer } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [FIXTURES] ------------------------------------------------------------------------

const stored = Layer.unwrap(Effect.as(fakeUxpRuntime(), SecureStorage.layer.pipe(Layer.provideMerge(UxpHost.layer)))).pipe(Layer.provide(layer));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(stored, { buildPerTest: true })('SecureStorage', (suite) => {
    suite.effect(
        'answers what was stored as text and as bytes, and nothing for a key it lacks',
        Effect.fnUntraced(function* () {
            const store = yield* KeyValueStore.KeyValueStore;
            yield* store.set('token', 'کلید');
            yield* store.set('seed', new Uint8Array([0, 255, 128]));
            assert.deepStrictEqual(yield* Effect.all([store.get('token'), store.getUint8Array('seed'), store.get('absent'), store.keys, store.size]), ['کلید', new Uint8Array([0, 255, 128]), undefined, ['token', 'seed'], 2]);
        }),
    );

    suite.effect(
        'removes one key, passes over a key it lacks, and clears a store that is empty already, which the host rejects',
        Effect.fnUntraced(function* () {
            const store = yield* KeyValueStore.KeyValueStore;
            yield* Effect.all([store.set('token', 'a'), store.set('seed', 'b')]);
            yield* Effect.all([store.remove('token'), store.remove('absent')]);
            assert.deepStrictEqual(yield* store.keys, ['seed']);
            yield* Effect.all([store.clear, store.clear]);
            assert.strictEqual(yield* store.size, 0);
        }),
    );

    suite.effect(
        'removes a key whose value the host can no longer read, as after a move to another machine',
        Effect.fnUntraced(function* () {
            const [store, { uxp }] = yield* Effect.all([KeyValueStore.KeyValueStore, UxpHost]);
            yield* store.set('token', 'a');
            vi.spyOn(uxp.storage.secureStorage, 'getItem').mockRejectedValue(new Error('cannot decrypt'));
            assert.strictEqual((yield* Effect.flip(store.get('token'))).method, 'get');
            yield* store.remove('token');
            assert.isEmpty(yield* store.keys);
        }),
    );
});
