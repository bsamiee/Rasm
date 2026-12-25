import { assert, describe, it } from '@effect/vitest';
import { HostObject } from '@rasm/object-model/host-object';
import { Predicate, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const INHERITING_TEXT: unknown = Object.create({ toString: () => 'inherited' });
const INHERITING_ACTIVE: unknown = Object.create({ active: true });

// --- [TESTS] ---------------------------------------------------------------------------

describe(HostObject, () => {
    it.each([
        { holder: 'a prototype alone', value: INHERITING_TEXT, accepted: false },
        { holder: 'the object itself', value: { toString: () => 'own' }, accepted: true },
        { holder: 'the object as text', value: { toString: 'own' }, accepted: false },
    ])('answers $accepted to a member every object inherits when $holder holds it', ({ value, accepted }) => {
        assert.strictEqual(Schema.is(HostObject({ toString: HostObject.Callable }))(value), accepted);
    });

    it.each([
        { holder: 'null', value: null, accepted: false },
        { holder: 'a prototype', value: INHERITING_ACTIVE, accepted: true },
        { holder: 'an object with a mistyped optional field', value: { active: true, name: 3 }, accepted: false },
    ])('answers $accepted to fields $holder holds', ({ value, accepted }) => {
        assert.strictEqual(Schema.is(HostObject({ active: Schema.Boolean, name: Schema.optionalKey(Schema.String) }))(value), accepted);
    });

    it.each([
        { holder: 'a function', value: Object.assign(() => 'render', { status: 'ready' }), accepted: true },
        { holder: 'a function without its fields', value: () => 'render', accepted: false },
        { holder: 'an object', value: { status: 'ready' }, accepted: false },
    ])('answers $accepted to $holder where a callable with fields is declared', ({ value, accepted }) => {
        assert.strictEqual(Schema.is(HostObject({ status: Schema.String }, Predicate.isFunction))(value), accepted);
    });

    it('names every member a host module lacks or mistypes by its path', () => {
        const Module = HostObject({ app: HostObject({ version: Schema.String, beginUndoGroup: HostObject.Callable, endUndoGroup: HostObject.Callable }), constants: Schema.Unknown });
        const refused = Schema.decodeUnknownResult(Module)({ app: { version: 27, endUndoGroup: () => undefined } });
        assert.deepStrictEqual(
            Result.mapError(refused, ({ message }) => message.split(/\n(?! )/v)),
            Result.fail(['Expected string\n  at ["app"]["version"]', 'Missing key\n  at ["app"]["beginUndoGroup"]', 'Missing key\n  at ["constants"]']),
        );
    });
});
