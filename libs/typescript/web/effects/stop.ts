import type { ColorScheme } from '@rasm/color/theme/scheme';
import { Predicate, Schema } from 'effect';
import { Quantity } from '#/quantity';

// --- [TYPES] ---------------------------------------------------------------------------

const ThemeColor = Schema.declare((value): value is (typeof ColorScheme.Token)['Type'] | (`${string}-${(typeof ColorScheme.ToneRole)['Type']}` & {}) | `${(typeof ColorScheme.ScaleName)['Type']}-${number}` => Predicate.isString(value), { expected: 'color name of the theme' });

const CssColor = Schema.declare((value): value is { readonly toCss: () => string } => Predicate.hasProperty(value, 'toCss'), { expected: 'color that writes itself as CSS' });

class Stop extends Schema.Opaque<Stop>()(Schema.Struct({ color: Schema.Union([ThemeColor, CssColor]), alpha: Schema.optionalKey(Quantity), position: Schema.optionalKey(Quantity) })) {
    static toCss({ color, alpha }: Pick<Stop, 'color' | 'alpha'>): string {
        const solid = Predicate.isString(color) ? `var(--color-${color})` : color.toCss();
        return alpha === undefined ? solid : `color-mix(in oklab, ${solid} ${Quantity.toPercentage(alpha)}, transparent)`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stop };
