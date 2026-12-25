import { assert, describe, it } from '@effect/vitest';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { Array, Result, Schema, SchemaIssue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeSync(Shortcut);
const encode = Schema.encodeSync(Shortcut);
const read = Schema.decodeUnknownResult(Shortcut);
const listIssues = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [TESTS] ---------------------------------------------------------------------------

describe('Shortcut', () => {
    it.each(['👩‍🎨', 'a\u0308', 'tab', 'f1', 'f20', 'globe', 'missionControl', 0, 65_535] as const)('reads %s as one key without modifiers', (key) => {
        assert.deepStrictEqual(decode({ key }), { key, modifiers: [] });
        assert.deepStrictEqual(encode({ key, modifiers: ['option', 'shift'] }), { key, modifiers: ['option', 'shift'] });
    });

    it.each(['', 'a\u0308b', '👩‍🎨👨‍🎨', 'f0', 'f21', -1, 65_536])('refuses %s as a key', (key) => {
        assert.deepStrictEqual(Array.dedupe(listIssues(read({ key }).pipe(Result.flip, Result.getOrThrow).issue).issues.map(({ path }) => path)), [['key']]);
    });
});
