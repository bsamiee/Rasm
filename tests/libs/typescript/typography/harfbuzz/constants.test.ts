import { assert, it } from '@effect/vitest';
import { Schema } from 'effect';
import { tagFromString, tagToString } from 'harfbuzzjs/constants';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { text: 'GSUB', tag: 0x47_53_55_42, written: 'GSUB' },
    { text: 'cvt', tag: 0x63_76_74_20, written: 'cvt ' },
    { text: 'kern2', tag: 0x6b_65_72_6e, written: 'kern' },
    { text: 'ab\0c', tag: 0x61_62_20_20, written: 'ab  ' },
    { text: '', tag: 0, written: '\0\0\0\0' },
])('converts "$text" to tag $tag as hb_tag_from_string does, and tag $tag to "$written" as hb_tag_to_string does', ({ text, tag, written }) => {
    assert.deepStrictEqual([tagFromString(text), tagToString(tag)], [tag, written]);
});

it.prop(
    'converts every tag of one to four printable ASCII characters back to itself padded with spaces to four',
    { codes: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0x20, maximum: 0x7e }))).check(Schema.isBetweenLength(1, 4)) },
    ({ codes }) => {
        const text = String.fromCharCode(...codes);
        assert.strictEqual(tagToString(tagFromString(text)), text.padEnd(4, ' '));
    },
);
