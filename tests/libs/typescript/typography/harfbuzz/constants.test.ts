import { assert, it } from '@effect/vitest';
import { Schema } from 'effect';
import { hb_untag } from 'harfbuzzjs/engine/helpers';
import { tagFromString } from 'harfbuzzjs/memory';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { text: 'GSUB', tag: 0x47_53_55_42, written: 'GSUB' },
    { text: 'cvt', tag: 0x63_76_74_20, written: 'cvt ' },
    { text: 'kern2', tag: 0x6b_65_72_6e, written: 'kern' },
    { text: 'ab\0c', tag: 0x61_62_20_20, written: 'ab  ' },
    { text: '', tag: 0, written: '\0\0\0\0' },
])('converts "$text" to tag $tag as hb_tag_from_string does, and tag $tag to "$written" as hb_tag_to_string does', ({ text, tag, written }) => {
    assert.deepStrictEqual([tagFromString(text), hb_untag(tag)], [tag, written]);
});

it.prop('packs printable ASCII into four big-endian bytes with a space for each missing character', { codes: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0x20, maximum: 0x7e }))).check(Schema.isBetweenLength(1, 5)) }, ({ codes }) => {
    const bytes = Uint8Array.of(0x20, 0x20, 0x20, 0x20);
    bytes.set(codes.slice(0, bytes.length));
    const tag = new DataView(bytes.buffer).getUint32(0);
    assert.deepStrictEqual([tagFromString(String.fromCharCode(...codes)), hb_untag(tag)], [tag, String.fromCharCode(...bytes)]);
});
