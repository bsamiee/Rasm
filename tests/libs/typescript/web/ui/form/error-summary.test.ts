import { assert, it } from '@effect/vitest';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { Effect, Option, Result, Schema } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [MODELS] --------------------------------------------------------------------------

const form = Schema.Struct({ contact: Schema.Struct({ email: Schema.String.check(Schema.isPattern(/@/v, { expected: 'email contains @' })) }), guests: Schema.Array(Schema.Struct({ age: Schema.Int.check(Schema.isGreaterThanOrEqualTo(18, { expected: 'adult age' })) })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it('preserves nested object and array locations rather than addressing errors by flattened names', () => {
    const failure = Schema.decodeResult(form, { errors: 'all' })({ contact: { email: 'missing' }, guests: [{ age: 19 }, { age: 14 }] }).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual(ErrorSummary.lines(failure.issue), [
        { path: ['contact', 'email'], message: 'Expected email contains @' },
        { path: ['guests', 1, 'age'], message: 'Expected adult age' },
    ]);
    assert.deepStrictEqual(ErrorSummary.at(failure.issue, ['guests', 1, 'age']), ['Expected adult age']);
    assert.deepStrictEqual(ErrorSummary.at(failure.issue, ['guests', '1', 'age']), []);
});

it.effect(
    'focuses a displayed validation summary and emits the exact selected error path',
    Effect.fnUntraced(function* () {
        const invalid = Schema.decodeUnknownResult(Schema.Struct({ guest: Schema.Struct({ age: Schema.Int }) }))({ guest: { age: 'young' } }).pipe(Result.flip, Result.getOrThrow);
        const play = yield* HtmlPlay.make(ErrorSummary, { issue: Option.some(invalid.issue), heading: 'Correct your reservation' });
        const alert = HtmlLocator.role('alert');
        yield* play.expect(alert).toBeFocused();
        yield* play.expect(HtmlLocator.role('heading', { name: 'Correct your reservation' })).toExist();
        yield* play.click(HtmlLocator.role('button', { name: /^guest › age · /v }));
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Selected', path: ['guest', 'age'] }]);
        play.root.setProps({ issue: Option.none() });
        yield* play.expect(alert).toBeAbsent();
    }, Effect.provide(TestHost.layer())),
);
