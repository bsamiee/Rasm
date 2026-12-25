import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Extent = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class SpriteSymbol extends Schema.Class<SpriteSymbol, { readonly brand: unique symbol }>('SpriteSymbol')({ id: Schema.String.check(Schema.isPattern(/^[A-Z_a-z][\w\-.]*$/v)), viewBox: Schema.Tuple([Schema.Finite, Schema.Finite, Extent, Extent]), sheet: Schema.optionalKey(Schema.String) }) {
    get href(): string {
        return `${this.sheet ?? ''}#${this.id}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteSymbol };
