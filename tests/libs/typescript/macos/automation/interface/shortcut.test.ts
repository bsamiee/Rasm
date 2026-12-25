import { assert, describe, it } from '@effect/vitest';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { Array, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeSync(Shortcut);
const { validate } = Schema.toStandardSchemaV1(Shortcut, { parseOptions: { errors: 'first' } })['~standard'];

// --- [TESTS] ---------------------------------------------------------------------------

describe('Shortcut', () => {
    it.each(['👩‍🎨', 'a\u0308', 'tab', 'f1', 'f20', 0, 65_535] as const)('reads %s as one key without modifiers', (key) => {
        assert.deepStrictEqual(decode({ key }), { key, modifiers: [] });
    });

    it.each(['', 'a\u0308b', '👩‍🎨👨‍🎨', 'f0', 'f21', -1, 65_536])('refuses %s as a key', async (key) => {
        const { issues = [] } = await validate({ key });
        assert.deepStrictEqual<unknown>(Array.dedupe(issues.map(({ path }) => path)), [['key']]);
    });
});
