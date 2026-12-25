import { assert, it } from '@effect/vitest';
import { Array, Effect, MutableRef } from 'effect';
import { emulateMedia } from '#/web/emulate-media';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { features: { colorScheme: 'dark' }, query: '(prefers-color-scheme: dark)' },
    { features: { contrast: 'more' }, query: '(prefers-contrast: more)' },
    { features: { forcedColors: 'active' }, query: '(forced-colors: active)' },
    { features: { media: 'print' }, query: 'print' },
    { features: { reducedMotion: 'reduce' }, query: '(prefers-reduced-motion: reduce)' },
] as const)(
    'holds $query until its scope ends',
    Effect.fnUntraced(function* ({ features, query }) {
        const list = matchMedia(query);

        yield* Effect.scoped(
            Effect.andThen(
                emulateMedia(features),
                Effect.sync(() => assert.isTrue(list.matches)),
            ),
        );

        assert.isFalse(list.matches);
    }),
);

it.effect(
    'gives an outer scope its values back, and goes on once the page heard each change',
    Effect.fnUntraced(function* () {
        const scheme = matchMedia('(prefers-color-scheme: dark)');
        const motion = matchMedia('(prefers-reduced-motion: reduce)');
        const heard = MutableRef.make<readonly boolean[]>([]);
        scheme.addEventListener('change', ({ matches }) => {
            MutableRef.update(heard, Array.append(matches));
        });

        yield* Effect.scoped(
            Effect.gen(function* () {
                yield* emulateMedia({ colorScheme: 'dark' });
                assert.deepStrictEqual(MutableRef.get(heard), [true]);
                yield* Effect.scoped(
                    Effect.andThen(
                        emulateMedia({ colorScheme: 'light', reducedMotion: 'reduce' }),
                        Effect.sync(() => assert.deepStrictEqual([MutableRef.get(heard), motion.matches], [[true, false], true])),
                    ),
                );
                assert.deepStrictEqual([MutableRef.get(heard), motion.matches], [[true, false, true], false]);
            }),
        );

        assert.deepStrictEqual(MutableRef.get(heard), [true, false, true, false]);
    }),
);
