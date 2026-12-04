import { Specifier } from '@rasm/object-model/specifier';
import type indesign from 'adobe:indesign';
import { Schema } from 'effect';
import type { Fields } from '#/scripting/records.shared';

// --- [MODELS] --------------------------------------------------------------------------

const swatchFields = { parentColorGroup: Schema.OptionFromOptionalKey(Specifier.Reference) } satisfies Fields<indesign.AnySwatch>;
class Swatch extends Schema.TaggedClass<Swatch, { readonly brand: unique symbol }>()('Swatch', swatchFields) {}
class Color extends Schema.TaggedClass<Color, { readonly brand: unique symbol }>()('Color', { ...swatchFields, model: Schema.String, space: Schema.String, colorValue: Schema.Array(Schema.Finite) } satisfies Fields<indesign.Color>) {}
class Tint extends Schema.TaggedClass<Tint, { readonly brand: unique symbol }>()('Tint', { ...swatchFields, baseColor: Specifier.Reference, tintValue: Schema.Finite } satisfies Fields<indesign.Tint>) {}
class Gradient extends Schema.TaggedClass<Gradient, { readonly brand: unique symbol }>()('Gradient', {
    ...swatchFields,
    type: Schema.String,
    gradientStops: Schema.Array(Schema.Struct({ stopColor: Specifier.Reference, location: Schema.Finite, midpoint: Schema.Finite } satisfies Fields<indesign.GradientStop>)),
} satisfies Fields<indesign.Gradient>) {}
class MixedInk extends Schema.TaggedClass<MixedInk, { readonly brand: unique symbol }>()('MixedInk', { ...swatchFields, baseColor: Specifier.Reference, inkPercentages: Schema.Array(Schema.Finite) } satisfies Fields<indesign.MixedInk>) {}
class MixedInkGroup extends Schema.TaggedClass<MixedInkGroup, { readonly brand: unique symbol }>()('MixedInkGroup', swatchFields) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color, Gradient, MixedInk, MixedInkGroup, Swatch, Tint };
