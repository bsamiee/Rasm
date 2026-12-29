import { Array, Predicate, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Quantity } from '#/quantity';
import { Stop } from '#/stop';

// --- [VALUES] --------------------------------------------------------------------------

const LEVELS = 2 ** 8 - 1;

// --- [TYPES] ---------------------------------------------------------------------------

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
    Solid: Struct.pick(Stop.fields, ['color', 'alpha']),
    Linear: { angle: Quantity, ...Stops },
    Radial: { center: Point, radius: Schema.Union([Point, Schema.Struct({ pixels: Quantity })]), ...Stops },
    Conic: { center: Point, angle: Quantity, ...Stops },
    Image: { href: Schema.NonEmptyString, center: Point, size: Schema.Union([Schema.Literals(['cover', 'contain']), Point]), repeat: Schema.optionalKey(Schema.Boolean) },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const place = ({ x, y }: typeof Point.Type): string => `${Quantity.toPercentage(x)} ${Quantity.toPercentage(y)}`;

const easeStops = (from: Stop, to: Stop, interpolation: string): readonly string[] => {
    const steps = Math.ceil((Math.PI * Math.sqrt(LEVELS)) / 4);
    const blend = `color-mix(in ${interpolation}, ${Stop.toCss(from)}, ${Stop.toCss(to)}`;
    return Array.makeBy(steps - 1, (step) => `${blend} ${100 * Quantity.curves.smooth.evaluate((step + 1) / steps)}%)`);
};

const gradient = (kind: 'linear' | 'radial' | 'conic', geometry: string, { stops, tile, repeat = false, eased = false, interpolation = 'oklab' }: Schema.Struct.Type<typeof Stops>): string => {
    const [space = interpolation] = interpolation.split(' ');
    const stopList = stops.flatMap((stop, index) => {
        const previous = eased ? stops[index - 1] : undefined;
        return [...(previous === undefined ? [] : easeStops(previous, stop, interpolation)), stop.position === undefined ? Stop.toCss(stop) : `${Stop.toCss(stop)} ${Quantity.toPercentage(stop.position)}`];
    });
    const image = `${repeat ? 'repeating-' : ''}${kind}-gradient(${geometry} in ${eased ? space : interpolation}, ${stopList.join(', ')})`;
    return tile === undefined ? image : `${image} calc(${Quantity.toCss(tile.x ?? 0)} * ${tile.width}${tile.unit}) calc(${Quantity.toCss(tile.y ?? 0)} * ${tile.height}${tile.unit}) / ${tile.width}${tile.unit} ${tile.height}${tile.unit}`;
};

const Paint = Object.assign(Kinds, {
    Stop,
    levels: LEVELS,
    rampColors: (computed: string): readonly string[] => computed.match(/[\w#\-]+(?:\([^\)]*\))?/gv) ?? [],
    blurExtent: (deviation: number): number => deviation * Math.sqrt(2 * Math.log(LEVELS / 2)),
    fadeEdges: ({ x = 0, y = 0 }: { readonly x?: number; readonly y?: number }) => {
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
                        { color, alpha: 0, position: 0 },
                        { color, position: fade },
                        { color, position: 1 - fade },
                        { color, alpha: 0, position: 1 },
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

export { Paint };
