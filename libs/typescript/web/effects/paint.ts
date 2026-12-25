import type { ColorScheme } from '@rasm/color/theme/scheme';
import { Predicate, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Quantity } from '#/quantity';

// --- [TYPES] ---------------------------------------------------------------------------

const Themed = Schema.declare((value): value is (typeof ColorScheme.Token)['Type'] | (`${string}-${(typeof ColorScheme.Channel)['Type']}` & {}) | `${(typeof ColorScheme.Scale)['Type']}-${number}` => Predicate.isString(value), { expected: 'color name of the theme' });

const Own = Schema.declare((value): value is { readonly toCss: () => string } => Predicate.hasProperty(value, 'toCss'), { expected: 'color that writes itself as CSS' });

const Stop = Schema.Struct({ color: Schema.Union([Themed, Own]), alpha: Schema.optionalKey(Quantity), at: Schema.optionalKey(Quantity) });

const Point = Schema.Struct({ x: Quantity, y: Quantity });

const Stops = { stops: Schema.NonEmptyArray(Stop), repeat: Schema.optionalKey(Schema.Boolean), interpolation: Schema.optionalKey(Schema.Literals(['oklab', 'oklch', 'oklch longer hue', 'display-p3', 'srgb', 'srgb-linear'])) };

const Kinds = UiSchema.TaggedEnum({ Solid: { color: Stop.fields.color, alpha: Stop.fields.alpha }, Linear: { angle: Quantity, ...Stops }, Radial: { center: Point, radius: Schema.Union([Point, Schema.Struct({ pixels: Quantity })]), ...Stops }, Conic: { center: Point, angle: Quantity, ...Stops } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const share = (quantity: typeof Quantity.Type): string => `calc(${Quantity.toCss(quantity)} * 100%)`;

const place = ({ x, y }: typeof Point.Type): string => `${share(x)} ${share(y)}`;

const tinted = ({ color, alpha }: Pick<typeof Stop.Type, 'color' | 'alpha'>): string => {
    const solid = Predicate.isString(color) ? `var(--color-${color})` : color.toCss();
    return alpha === undefined ? solid : `color-mix(in oklab, ${solid} ${share(alpha)}, transparent)`;
};

const gradient = (kind: 'linear' | 'radial' | 'conic', geometry: string, { stops, repeat = false, interpolation = 'oklab' }: Schema.Struct.Type<typeof Stops>): string =>
    `${repeat ? 'repeating-' : ''}${kind}-gradient(${geometry} in ${interpolation}, ${stops.map((stop) => (stop.at === undefined ? tinted(stop) : `${tinted(stop)} ${share(stop.at)}`)).join(', ')})`;

const Paint = Object.assign(Kinds, {
    Stop: Object.assign(Stop, { toCss: tinted }),
    toCss: Kinds.match({
        Solid: (solid) => `linear-gradient(${tinted(solid)} 0 0)`,
        Linear: ({ angle, ...rest }) => gradient('linear', `calc(${Quantity.toCss(angle)} * 1deg)`, rest),
        Radial: ({ center, radius, ...rest }) => gradient('radial', `${'pixels' in radius ? `circle calc(${Quantity.toCss(radius.pixels)} * 1px)` : place(radius)} at ${place(center)}`, rest),
        Conic: ({ center, angle, ...rest }) => gradient('conic', `from calc(${Quantity.toCss(angle)} * 1deg) at ${place(center)}`, rest),
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paint };
