import { Containment } from '@rasm/object-model/containment';
import { Schema } from 'effect';
import { it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAMED = Schema.Struct({ name: Schema.String });
const PALETTE = { swatches: [{ name: 'Ink' }] };

// --- [COMPOSITION] ---------------------------------------------------------------------

it('accepts valid kind key and rejects missing or mismatched key fields', () => {
    Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: NAMED });
    // @ts-expect-error swatch holds no tint member
    Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: Schema.Struct({ tint: Schema.String }) });
    // @ts-expect-error swatch name is text, not number
    Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: Schema.Struct({ name: Schema.Int }) });
    // @ts-expect-error lookup answers key field kind states
    Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: NAMED, by: { tint: () => PALETTE.swatches[0] } });
});
