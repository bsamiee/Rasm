import type { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Predicate, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Quantity } from '#/quantity';

// --- [VALUES] --------------------------------------------------------------------------

const LEVELS = 255;

// --- [TYPES] ---------------------------------------------------------------------------

const ThemeColor = Schema.declare((value): value is (typeof ColorScheme.Token)['Type'] | (`${string}-${(typeof ColorScheme.Channel)['Type']}` & {}) | `${(typeof ColorScheme.Scale)['Type']}-${number}` => Predicate.isString(value), { expected: 'color name of the theme' });

const CssColor = Schema.declare((value): value is { readonly toCss: () => string } => Predicate.hasProperty(value, 'toCss'), { expected: 'color that writes itself as CSS' });

class Stop extends Schema.Opaque<Stop>()(Schema.Struct({ color: Schema.Union([ThemeColor, CssColor]), alpha: Schema.optionalKey(Quantity), at: Schema.optionalKey(Quantity) })) {
    static toCss({ color, alpha }: Pick<Stop, 'color' | 'alpha'>): string {
        const solid = Predicate.isString(color) ? `var(--color-${color})` : color.toCss();
        return alpha === undefined ? solid : `color-mix(in oklab, ${solid} ${Quantity.toPercentage(alpha)}, transparent)`;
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

const place = ({ x, y }: typeof Point.Type): string => `${Quantity.toPercentage(x)} ${Quantity.toPercentage(y)}`;

const easeStops = (from: Stop, to: Stop, interpolation: string): readonly string[] => {
    const steps = Math.ceil((Math.PI * Math.sqrt(LEVELS)) / 4);
    return Array.makeBy(steps - 1, (step) => `color-mix(in ${interpolation}, ${Stop.toCss(from)}, ${Stop.toCss(to)} ${100 * Quantity.curves.smooth.at((step + 1) / steps)}%)`);
};

const gradient = (kind: 'linear' | 'radial' | 'conic', geometry: string, { stops, tile, repeat = false, eased = false, interpolation = 'oklab' }: Schema.Struct.Type<typeof Stops>): string => {
    const [space = interpolation] = interpolation.split(' ');
    const stopList = stops.flatMap((stop, index) => {
        const previous = eased ? stops[index - 1] : undefined;
        return [...(previous === undefined ? [] : easeStops(previous, stop, interpolation)), stop.at === undefined ? Stop.toCss(stop) : `${Stop.toCss(stop)} ${Quantity.toPercentage(stop.at)}`];
    });
    const image = `${repeat ? 'repeating-' : ''}${kind}-gradient(${geometry} in ${eased ? space : interpolation}, ${stopList.join(', ')})`;
    return tile === undefined ? image : `${image} calc(${Quantity.toCss(tile.x ?? 0)} * ${tile.width}${tile.unit}) calc(${Quantity.toCss(tile.y ?? 0)} * ${tile.height}${tile.unit}) / ${tile.width}${tile.unit} ${tile.height}${tile.unit}`;
};

const Paint = Object.assign(Kinds, {
    Stop,
    blurExtent: (deviation: number): number => deviation * Math.sqrt(2 * Math.log(LEVELS / 2)),
    edges: ({ x = 0, y = 0 }: { readonly x?: number; readonly y?: number }) => {
        const color = { toCss: () => '#000' };
        return [
            { angle: 90, fade: x },
            { angle: 180, fade: y },
        ]
            .filter(({ fade }) => fade > 0)
            .map(({ angle, fade }) =>
                Kinds.Linear({
                    angle,
                    eased: true,
                    stops: [
                        { color, alpha: 0, at: 0 },
                        { color, at: fade },
                        { color, at: 1 - fade },
                        { color, alpha: 0, at: 1 },
                    ],
                }),
            );
    },
    toCss: Kinds.match({
        Solid: (solid) => `linear-gradient(${Stop.toCss(solid)} 0 0)`,
        Linear: ({ angle, ...rest }) => gradient('linear', `calc(${Quantity.toCss(angle)} * 1deg)`, rest),
        Radial: ({ center, radius, ...rest }) => gradient('radial', `${'pixels' in radius ? `circle calc(${Quantity.toCss(radius.pixels)} * 1px)` : place(radius)} at ${place(center)}`, rest),
        Conic: ({ center, angle, ...rest }) => gradient('conic', `from calc(${Quantity.toCss(angle)} * 1deg) at ${place(center)}`, rest),
        Image: ({ href, center, size, repeat = false }) => `url("${href.replaceAll(/[\n\f\r"\\]/gv, (character) => `\\${character.charCodeAt(0).toString(16)} `)}") ${place(center)} / ${Predicate.isString(size) ? size : place(size)} ${repeat ? 'repeat' : 'no-repeat'}`,
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paint, type Stop };
