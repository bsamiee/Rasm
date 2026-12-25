import type { SerializeOptions } from 'colorjs.io/fn';
import { Schema, SchemaGetter } from 'effect';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

class AdaptiveColor extends Schema.Class<AdaptiveColor, { readonly brand: unique symbol }>('AdaptiveColor')({ light: Color, dark: Color }) {
    static readonly Input = Schema.Union([Schema.toType(AdaptiveColor), Schema.Struct({ light: Color.FromInput, dark: Color.FromInput }), Color.FromInput]).pipe(
        Schema.decodeTo(Schema.toType(AdaptiveColor), { decode: SchemaGetter.transform((input) => ('light' in input ? AdaptiveColor.of(input.light, input.dark) : AdaptiveColor.of(input))), encode: SchemaGetter.passthrough() }),
    );

    static readonly of = (light: Color, dark: Color = light): AdaptiveColor => AdaptiveColor.make({ light, dark }, { disableChecks: true });

    get isAdaptive(): boolean {
        return !this.light.equals(this.dark);
    }

    map(f: (color: Color, mode: 'light' | 'dark') => Color): AdaptiveColor {
        return AdaptiveColor.of(f(this.light, 'light'), f(this.dark, 'dark'));
    }

    toCss(options?: SerializeOptions): string {
        return this.isAdaptive ? `light-dark(${this.light.toCss(options)}, ${this.dark.toCss(options)})` : this.light.toCss(options);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AdaptiveColor };
