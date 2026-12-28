import { MapToL, OKLCH, convert, gamutMapOKLCH, isRGBInGamut } from '@texel/color';
import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { zdiv } from 'colorjs.io/src/util.js';
import { Array, Effect, Number, Option, Predicate, Record, Schema, flow } from 'effect';
import { Color } from '#/color';

// --- [VALUES] --------------------------------------------------------------------------

const REACH = Record.map(Color.gamuts, ({ space }) =>
    Number.ReducerMax.combineAll(
        (
            [
                [1, 0, 0],
                [1, 1, 0],
                [0, 1, 0],
                [0, 1, 1],
                [0, 0, 1],
                [1, 0, 1],
            ] as const
        ).map((corner) => Color.of(space, corner).components(spaces.OKLCH)[1]),
    ),
);

const CANVASES = { srgb: 'sRGB', 'display-p3': 'P3' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Point = { readonly x: number; readonly y: number };

type Oklch = [lightness: number, chroma: number, hue: number];

const OklchAxis = Schema.Literals(['lightness', 'chroma', 'hue']);

const OkhsvAxis = Schema.Literals(['hue', 'saturation', 'value']);

const Axes = Schema.TaggedUnion({ Oklch: { x: OklchAxis, y: Schema.optionalKey(OklchAxis) }, Okhsv: { x: OkhsvAxis, y: Schema.optionalKey(OkhsvAxis) } });

class ColorPlane extends Schema.Class<ColorPlane, { readonly brand: unique symbol }>('ColorPlane')(
    Schema.Struct({ color: Color, gamut: Color.Gamut.pipe(Schema.withConstructorDefault(Effect.succeed('sRGB'))), axes: Axes.pipe(Schema.withConstructorDefault(Effect.succeed(Axes.cases.Oklch.make({ x: 'chroma', y: 'lightness' })))) }).check(
        Schema.makeFilter(({ axes }) => axes.x !== axes.y || 'axes of a plane differ'),
    ),
) {
    static readonly Axes = Axes;

    get maxChroma(): number {
        return REACH[this.gamut];
    }

    colorAt({ x, y = 0 }: { readonly x: number; readonly y?: number | undefined }): Color {
        return Color.of(spaces.OKLCH, mapToGamut[this.gamut](this.#oklch()({ x: Color.clampUnit(x), y: Color.clampUnit(y) })));
    }

    locate(color: Color): Point {
        const { x, y } = this.axes;
        const shares = this.#shares(color);
        return { x: Color.clampUnit(shares[x]), y: y === undefined ? 0 : Color.clampUnit(shares[y]) };
    }

    edge(gamut: typeof Color.Gamut.Type, count: number): Option.Option<readonly Point[]> {
        const { space } = Color.gamuts[gamut].boundary;
        const oklch = this.#oklch();
        const farthest = (point: (share: number) => Point) =>
            Option.getOrElse(
                Color.solve(point, (candidate) => isRGBInGamut(convert(oklch(candidate), OKLCH, space), 0), { start: 1, end: 0 }),
                () => point(0),
            );
        const boundaries = [(position: number) => farthest((x) => ({ x, y: position })), (position: number) => farthest((y) => ({ x: position, y }))];
        return Option.map(
            Array.findFirst(Array.zip([this.axes.x, this.axes.y], boundaries), ([axis]) => axis === 'chroma' || axis === 'saturation'),
            ([, boundary]) => Array.makeBy(count, (step) => boundary(zdiv(step, count - 1))),
        );
    }

    toImageData({ width, height = 1, colorSpace = 'srgb' }: { readonly width: number; readonly height?: number | undefined; readonly colorSpace?: keyof typeof CANVASES | undefined }) {
        const canvas = CANVASES[colorSpace];
        const { space } = Color.gamuts[canvas].boundary;
        const colorAt = flow(this.#oklch(), mapToGamut[this.gamut]);
        const oklch = canvas === this.gamut ? colorAt : flow(colorAt, mapToGamut[canvas]);
        const data = Uint8ClampedArray.from(
            Array.makeBy(width * height, (pixel) => {
                const [red = 0, green = 0, blue = 0] = convert(oklch({ x: zdiv(pixel % width, width - 1), y: 1 - zdiv(Math.floor(pixel / width), height - 1) }), OKLCH, space);
                return [red * 255, green * 255, blue * 255, 255];
            }).flat(),
        );
        return { width, height, data, colorSpace };
    }

    #shares(color: Color) {
        const [lightness, chroma] = color.components(spaces.OKLCH);
        const [, saturation, value] = color.components(Color.gamuts[this.gamut].okhsv);
        const hue = Option.getOrElse(
            Array.findFirst(
                [color, this.color].map((candidate) => candidate.to(spaces.OKLCH).coords[2]),
                Predicate.isNotNull,
            ),
            () => 0,
        );
        return { lightness, chroma: chroma / this.maxChroma, saturation, value, hue: (Number.between(hue, { minimum: 0, maximum: 360 }) ? hue : constrain(hue)) / 360 };
    }

    #oklch(): (point: Point) => Oklch {
        const { maxChroma, axes } = this;
        const { okhsv } = Color.gamuts[this.gamut];
        const read = { ...Record.map(this.#shares(this.color), (share) => (_point: Point) => share), [axes.y ?? axes.x]: ({ y }: Point) => y, [axes.x]: ({ x }: Point) => x };
        return Axes.match(axes, {
            Oklch:
                () =>
                (point: Point): Oklch => [read.lightness(point), read.chroma(point) * maxChroma, read.hue(point) * 360],
            Okhsv:
                () =>
                (point: Point): Oklch => {
                    const hue = read.hue(point) * 360;
                    const [lightness, chroma] = Color.convert([hue, read.saturation(point), read.value(point)], okhsv, spaces.OKLCH);
                    return [lightness, chroma, hue];
                },
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const mapToGamut = Record.map(Color.gamuts, ({ boundary, oklch }) => {
    const linear = boundary.space.base ?? boundary.space;
    return (coords: Oklch): Oklch => {
        const [lightness, chroma, hue] = coords;
        const maximum = lightness === 0 || lightness === 1 ? 0 : chroma;
        const mapped = maximum === 0 || isRGBInGamut(convert(coords, OKLCH, linear)) ? maximum : Number.clamp(gamutMapOKLCH([lightness, oklch.oogChroma, hue], boundary, OKLCH, undefined, MapToL)[1] ?? 0, { minimum: 0, maximum });
        return [lightness, mapped, hue];
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorPlane };
