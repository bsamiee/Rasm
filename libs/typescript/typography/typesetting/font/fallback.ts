import { Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class FontFallback extends Schema.Class<FontFallback, { readonly brand: unique symbol }>('FontFallback')({
    local: Schema.NonEmptyArray(Schema.String),
    sizeAdjust: Schema.Finite.check(Schema.isGreaterThan(0)),
    ...Struct.Record(['ascentOverride', 'descentOverride', 'lineGapOverride'], Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
}) {
    descriptors() {
        return Record.map({ 'size-adjust': this.sizeAdjust, 'ascent-override': this.ascentOverride, 'descent-override': this.descentOverride, 'line-gap-override': this.lineGapOverride }, (ratio) => `${ratio * (1 + 2 ** -22) * 100}%`);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontFallback };
