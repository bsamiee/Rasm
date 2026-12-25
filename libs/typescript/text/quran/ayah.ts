import { AYAH_MARK, ayahMark } from '@quran.ws/text';
import type { Digits } from '@rasm/format/digits';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Ayah extends Schema.Class<Ayah, { readonly brand: unique symbol }>('Ayah')({ surah: Schema.Int, number: Schema.Int, text: Schema.String, basmalah: Schema.OptionFromOptionalKey(Schema.String) }) {
    get reference() {
        return [this.surah, this.number] as const;
    }

    marks(digits?: Digits) {
        const printed = ayahMark(this.number);
        const mark = digits?.format(printed) ?? printed;
        return [mark, `\u{FD3F}${mark.slice(AYAH_MARK.length)}\u{FD3E}`] as const;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ayah };
