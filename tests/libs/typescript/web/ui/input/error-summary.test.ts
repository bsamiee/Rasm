import { assert, it } from '@effect/vitest';
import { InputErrorSummary } from '@rasm/web-ui/input/error-summary';
import { Effect, Option, Result, Schema } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const form = Schema.Struct({ contact: Schema.Struct({ email: Schema.String.check(Schema.isPattern(/@/v, { expected: 'email contains @' })) }), guests: Schema.Array(Schema.Struct({ age: Schema.Int.check(Schema.isGreaterThanOrEqualTo(18, { expected: 'adult age' })) })) });
const { issue } = Schema.decodeResult(form, { errors: 'all' })({ contact: { email: 'missing' }, guests: [{ age: 19 }, { age: 14 }] }).pipe(Result.flip, Result.getOrThrow);

// --- [TESTS] ---------------------------------------------------------------------------

it('preserves nested object and array locations rather than addressing errors by flattened names', () => {
    assert.deepStrictEqual(InputErrorSummary.lines(issue), [
        { path: ['contact', 'email'], message: 'Expected email contains @' },
        { path: ['guests', 1, 'age'], message: 'Expected adult age' },
    ]);
    assert.deepStrictEqual(InputErrorSummary.at(issue, ['guests', 1, 'age']), ['Expected adult age']);
    assert.deepStrictEqual(InputErrorSummary.at(issue, ['guests', '1', 'age']), []);
});

it.effect(
    'focuses a displayed validation summary and emits the exact selected error path',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(InputErrorSummary, { issue: Option.some(issue), heading: 'Correct your reservation' });
        const alert = HtmlLocator.role('alert');
        yield* play.expect(alert).toBeFocused();
        yield* play.expect(HtmlLocator.role('heading', { name: 'Correct your reservation' })).toExist();
        yield* play.click(HtmlLocator.role('button', { name: 'guests › 1 › age · Expected adult age' }));
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Selected', path: ['guests', 1, 'age'] }]);
        play.root.setProps({ issue: Option.none() });
        yield* play.expect(alert).toBeAbsent();
    }, Effect.provide(TestHost.layer())),
);
