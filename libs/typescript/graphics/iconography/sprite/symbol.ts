import { Box } from '@rasm/vector/primitives/box';
import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class SpriteSymbol extends Schema.Class<SpriteSymbol, { readonly brand: unique symbol }>('SpriteSymbol')({
    id: Schema.String.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9._-]*$/u)),
    viewBox: Box,
}) {
    // --- [ACCESSORS]

    get href(): `#${string}` {
        return `#${this.id}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteSymbol };
