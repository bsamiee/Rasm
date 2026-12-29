import { Box } from '@rasm/vector/primitives/box';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class SpriteSymbol extends Schema.Class<SpriteSymbol, { readonly brand: unique symbol }>('SpriteSymbol')({ id: Schema.String.check(Schema.isPattern(/^[A-Z_a-z][\w\-.]*$/v)), viewBox: Schema.Tuple([Schema.Finite, Schema.Finite, Box.Extent, Box.Extent]), sheet: Schema.optionalKey(Schema.String) }) {
    get href(): string {
        return `${this.sheet ?? ''}#${this.id}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteSymbol };
