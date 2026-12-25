import { MapToL, OKLCH, gamutMapOKLCH } from '@texel/color';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Number, Option, Record, Schema, flow } from 'effect';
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

const CANVASES = { srgb: Color.gamuts.sRGB.boundary, 'display-p3': Color.gamuts.P3.boundary } as const satisfies Record<PredefinedColorSpace, unknown>;

// --- [TYPES] ---------------------------------------------------------------------------

type Point = { readonly x: number; readonly y: number };

type Oklch = readonly [lightness: number, chroma: number, hue: number];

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
        return Color.of(spaces.OKLCH, this.#within()(this.#oklch()({ x: Color.clampUnit(x), y: Color.clampUnit(y) })));
    }

    locate(color: Color): Point {
        const { space, axes } = this.#model();
        const { coords } = color.to(space);
        const share = (along: 'across' | 'up') => Color.clampUnit(Number.sumAll(axes.map(({ [along]: span, held }, index) => Option.getOrElse(Number.divide(coords[index] ?? held, span), () => 0))));
        return { x: share('across'), y: share('up') };
    }

    edge(gamut: typeof Color.Gamut.Type, count: number): Option.Option<readonly Point[]> {
        const { boundary } = Color.gamuts[gamut];
        const { x, y } = this.axes;
        const oklch = this.#oklch();
        const within = (point: Point) => {
            const [lightness, , hue] = oklch(point);
            return (gamutMapOKLCH([lightness, 1, hue], boundary, OKLCH, [0, 0, 0], MapToL)[1] ?? 0) / this.reach;
        };
        const steps = Array.makeBy(count, (step) => fraction(step, count));
        return y !== undefined && (x === 'chroma' || y === 'chroma') ? Option.some(steps.map((along) => (x === 'chroma' ? { x: within({ x: 0, y: along }), y: along } : { x: along, y: within({ x: along, y: 0 }) }))) : Option.none();
    }

    toImageData({ width, height = 1, colorSpace = 'srgb' }: { readonly width: number; readonly height?: number | undefined; readonly colorSpace?: PredefinedColorSpace | undefined }): {
        readonly width: number;
        readonly height: number;
        readonly data: Uint8ClampedArray<ArrayBuffer>;
        readonly colorSpace: PredefinedColorSpace;
    } {
        const { [colorSpace]: canvas } = CANVASES;
        const oklch = canvas === Color.gamuts[this.gamut].boundary ? this.#oklch() : flow(this.#oklch(), this.#within());
        const data = Uint8ClampedArray.from(
            Array.makeBy(width * height, (pixel) => {
                const [red = 0, green = 0, blue = 0] = gamutMapOKLCH([...oklch({ x: fraction(pixel % width, width), y: 1 - fraction(Math.floor(pixel / width), height) })], canvas, canvas.space, [0, 0, 0], MapToL);
                return [red * 255, green * 255, blue * 255, 255];
            }).flat(),
        );
        return { width, height, data, colorSpace };
    }

    #model() {
        const { x, y } = this.axes;
        const spans = { lightness: 1, chroma: this.reach, hue: 360, saturation: 1, value: 1 };
        const { space, names } = Axes.match(this.axes, { Oklch: () => ({ space: spaces.OKLCH, names: OklchAxis.literals }), Okhsv: () => ({ space: Color.gamuts[this.gamut].okhsv, names: OkhsvAxis.literals }) });
        const components = this.color.components(space);
        return { space, hue: names.indexOf('hue'), axes: names.map((name, index) => ({ held: components[index] ?? 0, across: name === x ? spans[name] : 0, up: name === y ? spans[name] : 0 })) };
    }

    #oklch(): (point: Point) => Oklch {
        const { space, hue, axes } = this.#model();
        return ({ x, y }) => {
            const [first = 0, second = 0, third = 0] = axes.map(({ held, across, up }) => (across + up === 0 ? held : across * x + up * y));
            const [lightness, chroma] = space.to(spaces.OKLCH, [first, second, third]);
            return [lightness ?? 0, chroma ?? 0, hue === 0 ? first : third];
        };
    }

    #within(): (oklch: Oklch) => Oklch {
        const { boundary } = Color.gamuts[this.gamut];
        return (oklch) => {
            const [lightness = 0, chroma = 0, hue = 0] = gamutMapOKLCH([...oklch], boundary, OKLCH, [0, 0, 0], MapToL);
            return [lightness, chroma, hue];
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fraction = (step: number, count: number) => Option.getOrElse(Number.divide(step, count - 1), () => 0);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorPlane };
