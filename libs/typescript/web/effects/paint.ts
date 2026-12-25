import type { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Predicate, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Quantity } from '#/quantity';

// --- [OPERATIONS] ----------------------------------------------------------------------

const share = (quantity: typeof Quantity.Type): string => `calc(${Quantity.toCss(quantity)} * 100%)`;

// --- [TYPES] ---------------------------------------------------------------------------

const Themed = Schema.declare((value): value is (typeof ColorScheme.Token)['Type'] | (`${string}-${(typeof ColorScheme.Channel)['Type']}` & {}) | `${(typeof ColorScheme.Scale)['Type']}-${number}` => Predicate.isString(value), { expected: 'color name of the theme' });

const Own = Schema.declare((value): value is { readonly toCss: () => string } => Predicate.hasProperty(value, 'toCss'), { expected: 'color that writes itself as CSS' });

class Stop extends Schema.Opaque<Stop>()(Schema.Struct({ color: Schema.Union([Themed, Own]), alpha: Schema.optionalKey(Quantity), at: Schema.optionalKey(Quantity) })) {
    static toCss({ color, alpha }: Pick<Stop, 'color' | 'alpha'>): string {
        const solid = Predicate.isString(color) ? `var(--color-${color})` : color.toCss();
        return alpha === undefined ? solid : `color-mix(in oklab, ${solid} ${share(alpha)}, transparent)`;
    }
}

const Point = Schema.Struct({ x: Quantity, y: Quantity });

const Tile = Schema.Struct({ width: Schema.Finite, height: Schema.Finite, unit: Schema.Literals(['px', 'em']), x: Schema.optionalKey(Quantity), y: Schema.optionalKey(Quantity) });

const Stops = {
    stops: Schema.NonEmptyArray(Stop),
    repeat: Schema.optionalKey(Schema.Boolean),
    tile: Schema.optionalKey(Tile),
    eased: Schema.optionalKey(Schema.Boolean),
    interpolation: Schema.optionalKey(Schema.Literals(['oklab', 'oklch', 'oklch longer hue', 'oklch increasing hue', 'oklch decreasing hue', 'display-p3', 'display-p3-linear', 'srgb', 'srgb-linear'])),
};

const Kinds = UiSchema.TaggedEnum({
    Solid: { color: Stop.fields.color, alpha: Stop.fields.alpha },
    Linear: { angle: Quantity, ...Stops },
    Radial: { center: Point, radius: Schema.Union([Point, Schema.Struct({ pixels: Quantity })]), ...Stops },
    Conic: { center: Point, angle: Quantity, ...Stops },
    Image: { href: Schema.NonEmptyString, center: Point, size: Schema.Union([Schema.Literals(['cover', 'contain']), Point]), repeat: Schema.optionalKey(Schema.Boolean) },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const place = ({ x, y }: typeof Point.Type): string => `${share(x)} ${share(y)}`;

const joined = (stops: readonly Stop[]): readonly string[] => {
    const known = stops.map((stop, index) => ({ color: Stop.toCss(stop), at: Quantity.toCss(stop.at ?? index / Math.max(1, stops.length - 1)) }));
    const between = Array.zipWith(known, known.slice(1), (from, to) =>
        Array.makeBy(9, (step) => {
            const along = step / 8;
            return `color-mix(in oklab, ${to.color} ${100 * along ** 3 * (along * (6 * along - 15) + 10)}%, ${from.color}) calc((${from.at} + ${along} * (${to.at} - ${from.at})) * 100%)`;
        }),
    );
    return between.flat();
};

const gradient = (kind: 'linear' | 'radial' | 'conic', geometry: string, { stops, tile, repeat = false, eased = false, interpolation = 'oklab' }: Schema.Struct.Type<typeof Stops>): string => {
    const written = eased ? joined(stops) : stops.map((stop) => (stop.at === undefined ? Stop.toCss(stop) : `${Stop.toCss(stop)} ${share(stop.at)}`));
    const image = `${repeat ? 'repeating-' : ''}${kind}-gradient(${geometry} in ${interpolation}, ${written.join(', ')})`;
    return tile === undefined ? image : `${image} calc(${Quantity.toCss(tile.x ?? 0)} * ${tile.width}${tile.unit}) calc(${Quantity.toCss(tile.y ?? 0)} * ${tile.height}${tile.unit}) / ${tile.width}${tile.unit} ${tile.height}${tile.unit}`;
};

const Paint = Object.assign(Kinds, {
    Stop,
    edges: ({ x = 0, y = 0 }: { readonly x?: number; readonly y?: number }) => {
        const color = { toCss: () => '#000' };
        const across = (angle: number, reach: number) =>
            Kinds.Linear({
                angle,
                eased: true,
                stops: [
                    { color, alpha: 0, at: 0 },
                    { color, at: reach },
                    { color, at: 1 - reach },
                    { color, alpha: 0, at: 1 },
                ],
            });
        return [...(x > 0 ? [across(90, x)] : []), ...(y > 0 ? [across(180, y)] : [])];
    },
    toCss: Kinds.match({
        Solid: (solid) => `linear-gradient(${Stop.toCss(solid)} 0 0)`,
        Linear: ({ angle, ...rest }) => gradient('linear', `calc(${Quantity.toCss(angle)} * 1deg)`, rest),
        Radial: ({ center, radius, ...rest }) => gradient('radial', `${'pixels' in radius ? `circle calc(${Quantity.toCss(radius.pixels)} * 1px)` : place(radius)} at ${place(center)}`, rest),
        Conic: ({ center, angle, ...rest }) => gradient('conic', `from calc(${Quantity.toCss(angle)} * 1deg) at ${place(center)}`, rest),
        Image: ({ href, center, size, repeat = false }) => `url("${href.replaceAll('"', '%22')}") ${place(center)} / ${Predicate.isString(size) ? size : place(size)} ${repeat ? 'repeat' : 'no-repeat'}`,
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paint, type Stop };
