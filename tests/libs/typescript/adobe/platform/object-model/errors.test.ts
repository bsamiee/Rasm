import { assert, describe, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { ErrorReporter, Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ObjectModelError, () => {
    it('preserves the signed integer from a numbered host exception in reporting and the cause', () => {
        const cause = Object.assign(new Error('cannot write'), { number: -54 });
        const error = ObjectModelError.thrown('write', Option.some(9))(cause);
        assert.strictEqual(error.cause, cause);
        assert.deepStrictEqual(error.number, Option.some(-54));
        assert.strictEqual(error.message, 'write: thrown (9) (error -54)');
        assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: 'write', reason: 'Thrown', line: 9, number: -54 });
    });

    it.each([{ number: '54' }, { number: 2.5 }])('does not promote malformed host number from %j', (cause) => {
        const error = ObjectModelError.refused('save')(cause);
        assert.deepStrictEqual(error.number, Option.none());
        assert.strictEqual(error.message, 'save: refused');
        assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: 'save', reason: 'Refused' });
    });
});
