import { assert, describe, it } from '@effect/vitest';
import { HostObject } from '@rasm/object-model/host-object';
import { Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INHERITED_METHOD: unknown = Object.create({ toString: () => 'inherited' });
const INHERITED_MEMBER: unknown = Object.create({ active: true });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(HostObject, () => {
    it.each([
        { value: INHERITED_METHOD, valid: false, partition: 'custom inherited method' },
        { value: { toString: () => 'own' }, valid: true, partition: 'own callable method' },
        { value: { toString: 'not callable' }, valid: false, partition: 'own wrong-typed member' },
    ])('checks a prototype-key declaration against $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject({ toString: HostObject.Callable }))(value), valid);
    });

    it.each([
        { value: null, valid: false, partition: 'null' },
        { value: INHERITED_MEMBER, valid: true, partition: 'inherited host member' },
    ])('validates host fields for $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject({ active: Schema.Boolean, name: Schema.optionalKey(Schema.String) }))(value), valid);
    });

    it.each([
        { value: Object.assign(() => 'render', { status: 'ready' }), valid: true, partition: 'callable with fields' },
        { value: { status: 'ready' }, valid: false, partition: 'non-callable with fields' },
    ])('requires both a function and declared fields for $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject.callable({ status: Schema.String }))(value), valid);
    });
});
