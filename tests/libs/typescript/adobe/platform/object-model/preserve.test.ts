import { assert, describe, it } from '@effect/vitest';
import { preserve } from '@rasm/object-model/preserve';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

describe(preserve, () => {
    it.effect(
        'holds replaced preferences inside the scope and restores them when the body fails',
        Effect.fnUntraced(function* () {
            const preferences = { level: 'interactive', visible: true };
            const held = vi.fn<(during: object) => void>();
            const failed = yield* Effect.flip(preserve(preferences, { level: 'silent' }).pipe(Effect.andThen(Effect.sync(() => held({ ...preferences }))), Effect.andThen(Effect.fail('cancelled')), Effect.scoped));
            assert.deepStrictEqual([failed, held.mock.calls, preferences], ['cancelled', [[{ level: 'silent', visible: true }]], { level: 'interactive', visible: true }]);
        }),
    );

    it.effect(
        'names the preference whose setter refuses its replacement, and rolls back those changed before it',
        Effect.fnUntraced(function* () {
            const preferences = {
                level: 'interactive',
                get visible() {
                    return true;
                },
                set visible(next: boolean) {
                    Option.liftPredicate(next, Boolean).pipe(Option.getOrThrowWith(() => new Error('locked')));
                },
            };
            const failed = yield* Effect.flip(preserve(preferences, { level: 'silent', visible: false }).pipe(Effect.scoped));
            assert.deepStrictEqual([failed.reason, failed.subject, preferences.level], [{ _tag: 'Refused' }, 'property visible', 'interactive']);
        }),
    );

    it.effect(
        'writes back the values it was handed in place of those the target held',
        Effect.fnUntraced(function* () {
            const preferences = { level: 'interactive', visible: true };
            yield* preserve(preferences, { visible: false }, { level: 'silent', visible: true }).pipe(Effect.scoped);
            assert.deepStrictEqual(preferences, { level: 'silent', visible: true });
        }),
    );
});
