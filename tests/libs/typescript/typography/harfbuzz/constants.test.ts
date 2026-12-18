import { assert, it } from '@effect/vitest';
import { Schema } from 'effect';
import { tagFromString, tagToString } from 'harfbuzzjs/constants';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.prop(
    'round-trips every printable ASCII tag of up to 4 characters with trailing space padding',
    { codes: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0x20, maximum: 0x7e }))).check(Schema.isMaxLength(4)) },
    ({ codes }) => {
        const raw = String.fromCodePoint(...codes);
        const padded = raw.padEnd(4, ' ');
        const tag = tagFromString(raw);
        assert.strictEqual(tagToString(tag), padded);
        assert.strictEqual(tag >>> 0, ((padded.charCodeAt(0) << 24) | (padded.charCodeAt(1) << 16) | (padded.charCodeAt(2) << 8) | padded.charCodeAt(3)) >>> 0);
    },
    { arbitrary: { seed: 4001 } },
);
