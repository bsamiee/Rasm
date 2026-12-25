import { MapToL, OKLCH, convert, gamutMapOKLCH, isRGBInGamut } from '@texel/color';
import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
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

const CANVASES = { srgb: Color.gamuts.sRGB.boundary, 'display-p3': Color.gamuts.P3.boundary };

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

    get reach(): number {
        return REACH[this.gamut];
    }

    at({ x, y = 0 }: { readonly x: number; readonly y?: number | undefined }): Color {
        return Color.of(spaces.OKLCH, mapToGamut(this.gamut)(this.#oklch()({ x: Color.clampUnit(x), y: Color.clampUnit(y) })));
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
        const towards = [(position: number) => farthest((x) => ({ x, y: position })), (position: number) => farthest((y) => ({ x: position, y }))];
        return Option.map(
            Array.findFirst(Array.zip([this.axes.x, this.axes.y], towards), ([axis]) => axis === 'chroma' || axis === 'saturation'),
            ([, reached]) => Array.makeBy(count, (step) => reached(fraction(step, count))),
        );
    }

    toImageData({ width, height = 1, colorSpace = 'srgb' }: { readonly width: number; readonly height?: number | undefined; readonly colorSpace?: keyof typeof CANVASES | undefined }) {
        const canvas = CANVASES[colorSpace];
        const oklch = canvas === Color.gamuts[this.gamut].boundary ? this.#oklch() : flow(this.#oklch(), mapToGamut(this.gamut));
        const data = Uint8ClampedArray.from(
            Array.makeBy(width * height, (pixel) => {
                const [red = 0, green = 0, blue = 0] = gamutMapOKLCH(oklch({ x: fraction(pixel % width, width), y: 1 - fraction(Math.floor(pixel / width), height) }), canvas, canvas.space, [0, 0, 0], MapToL);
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
        return { lightness, chroma: chroma / this.reach, saturation, value, hue: (Number.between(hue, { minimum: 0, maximum: 360 }) ? hue : constrain(hue)) / 360 };
    }

    #oklch(): (point: Point) => Oklch {
        const { reach, axes } = this;
        const { okhsv } = Color.gamuts[this.gamut];
        const read = { ...Record.map(this.#shares(this.color), (share) => (_point: Point) => share), [axes.y ?? axes.x]: ({ y }: Point) => y, [axes.x]: ({ x }: Point) => x };
        return Axes.match(axes, {
            Oklch:
                () =>
                (point: Point): Oklch => [read.lightness(point), read.chroma(point) * reach, read.hue(point) * 360],
            Okhsv:
                () =>
                (point: Point): Oklch => {
                    const hue = read.hue(point) * 360;
                    const [lightness, chroma] = okhsv.to(spaces.OKLCH, [hue, read.saturation(point), read.value(point)]);
                    return [lightness ?? 0, chroma ?? 0, hue];
                },
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fraction = (step: number, count: number) => Option.getOrElse(Number.divide(step, count - 1), () => 0);

const mapToGamut =
    (gamut: typeof Color.Gamut.Type) =>
    ([lightness, chroma, hue]: Oklch): Oklch => {
        const [, most = 0] = gamutMapOKLCH([lightness, chroma, hue], Color.gamuts[gamut].boundary, OKLCH, [0, 0, 0], MapToL);
        return [lightness, Number.min(chroma, most), hue];
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorPlane };
