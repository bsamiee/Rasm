import { assert, describe, it } from '@effect/vitest';
import { listen } from '@rasm/object-model/listen';
import { Effect, Stream } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(listen, () => {
    it.effect(
        'streams the arguments of each host listener call and removes the listener it added once the stream ends',
        Effect.fnUntraced(function* () {
            const added = new Set<(...args: readonly [number, string]) => void>();
            const heard = yield* listen<readonly [number, string]>('suite updates', {
                add: (listener) => {
                    added.add(listener);
                    listener(3, 'three');
                    listener(5, 'five');
                },
                remove: (listener) => added.delete(listener),
            }).pipe(Stream.take(2), Stream.runCollect);
            assert.deepStrictEqual(heard, [
                [3, 'three'],
                [5, 'five'],
            ]);
            assert.strictEqual(added.size, 0);
        }),
    );
});
