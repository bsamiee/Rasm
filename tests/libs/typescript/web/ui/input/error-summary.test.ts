import { assert, it } from '@effect/vitest';
import { InputErrorSummary } from '@rasm/web-ui/input/error-summary';
import { Effect, Result, Schema, SchemaIssue } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const form = Schema.Struct({ contact: Schema.Struct({ email: Schema.String.check(Schema.isPattern(/@/v, { expected: 'email contains @' })) }), guests: Schema.Array(Schema.Struct({ age: Schema.Int.check(Schema.isGreaterThanOrEqualTo(18, { expected: 'adult age' })) })) });

// --- [FIXTURES] ------------------------------------------------------------------------

const { issues } = Schema.decodeResult(form, { errors: 'all' })({ contact: { email: 'missing' }, guests: [{ age: 19 }, { age: 14 }] }).pipe(
    Result.flip,
    Result.map(({ issue }) => SchemaIssue.makeFormatterStandardSchemaV1()(issue)),
    Result.getOrThrow,
);

// --- [TESTS] ---------------------------------------------------------------------------

it('preserves nested object and array locations rather than addressing errors by flattened names', () => {
    assert.deepStrictEqual(InputErrorSummary.at(issues, ['guests', 1, 'age']), ['Expected adult age']);
    assert.deepStrictEqual(InputErrorSummary.at(issues, ['guests', '1', 'age']), []);
    assert.deepStrictEqual(InputErrorSummary.at([{ path: [{ key: 'contact' }, 'email'], message: 'Taken' }], ['contact', 'email']), ['Taken']);
});

it.effect(
    'focuses a displayed validation summary and emits the exact selected error path',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(InputErrorSummary, { issues, heading: 'Correct your reservation' });
        const alert = HtmlLocator.role('alert');
        yield* play.expect(alert).toBeFocused();
        yield* play.expect(HtmlLocator.role('heading', { name: 'Correct your reservation' })).toExist();
        yield* play.click(HtmlLocator.role('button', { name: 'guests › 1 › age · Expected adult age' }));
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Selected', path: ['guests', 1, 'age'] }]);
        play.root.setProps({ issues: [] });
        yield* play.expect(alert).toBeAbsent();
        play.root.setProps({ issues, autofocus: false });
        yield* play.expect(alert).toBeFocused(false);
    }, Effect.provide(TestHost.layer())),
);
