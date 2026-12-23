import { assert, expect, it } from '@effect/vitest';
import { Locale } from '@rasm/format/locale';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Tag = Schema.toCodecJson(Locale);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownSync(Tag);

// --- [TESTS] ---------------------------------------------------------------------------

it('decodes a BCP 47 tag whose canonical form it encodes', () => {
    const locale = decode('ar-eg-u-nu-arab');
    assert.strictEqual(locale.numberingSystem, 'arab');
    assert.strictEqual(Schema.encodeSync(Tag)(locale), 'ar-EG-u-nu-arab');
});

it('refuses the underscore of a POSIX locale name', () => {
    expect(() => decode('en_US')).toThrow(Schema.SchemaError);
});
