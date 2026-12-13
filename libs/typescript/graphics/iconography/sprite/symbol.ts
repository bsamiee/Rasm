import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Extent = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class SpriteSymbol extends Schema.Class<SpriteSymbol, { readonly brand: unique symbol }>('SpriteSymbol')({
    id: Schema.String.check(Schema.isPattern(/^[A-Za-z_][\w.-]*$/u)),
    viewBox: Schema.Tuple([Schema.Finite, Schema.Finite, Extent, Extent]),
}) {
    // --- [ACCESSORS]

    get href(): `#${string}` {
        return `#${this.id}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteSymbol };
