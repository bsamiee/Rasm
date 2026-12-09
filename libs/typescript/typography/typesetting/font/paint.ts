import { Color } from '@rasm/color/color';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Data, Effect, Equal, Option, Order, Record, Schema, Struct } from 'effect';
import { type ColorLine, type ColorStop, type GlyphExtents, PaintFuncs } from 'harfbuzzjs';
import { PaintCompositeMode, PaintExtend } from 'harfbuzzjs/constants';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { Outline } from '#/shaping/outline';

// --- [TYPES] ---------------------------------------------------------------------------

type Tree<S extends 'Type' | 'Encoded'> =
    | (typeof Fill)[S]
    | { readonly _tag: 'Glyph'; readonly path: (typeof Path)[S]; readonly child: Tree<S> }
    | { readonly _tag: 'Clip'; readonly box: (typeof Box)[S]; readonly child: Tree<S> }
    | { readonly _tag: 'Transform'; readonly matrix: (typeof Transform)[S]; readonly child: Tree<S> }
    | { readonly _tag: 'Group'; readonly mode: typeof Mode.Type; readonly children: readonly Tree<S>[] };
type Paint = Tree<'Type'>;
type Wrap = (children: readonly Paint[]) => Option.Option<Paint>;
type Step = Data.TaggedEnum<{ Open: { readonly wrap: Wrap }; Close: { readonly wrap: Option.Option<Wrap> }; Draw: { readonly paint: Paint } }>;
type Frame = { readonly wrap: Wrap; readonly children: readonly Paint[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEPTH = 8;
const CHANNEL = 2 ** DEPTH - 1;
const IDENTITY = Transform.make({ a: 1, b: 0, c: 0, d: 1, e: 0, f: 0 });

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals(Struct.keys(PaintCompositeMode));
const Line = { stops: Schema.Array(Schema.Struct({ offset: Schema.Finite, color: Color })), extend: Schema.Literals(Struct.keys(PaintExtend)) };
const Circle = Schema.Struct({ center: Point, radius: Schema.Finite });
const Fill = Schema.Union([
    Schema.TaggedStruct('Solid', { color: Color }),
    Schema.TaggedStruct('Linear', { ...Line, start: Point, end: Point, rotation: Point }),
    Schema.TaggedStruct('Radial', { ...Line, inner: Circle, outer: Circle }),
    Schema.TaggedStruct('Sweep', { ...Line, center: Point, start: Path.Angle, end: Path.Angle }),
    Schema.TaggedStruct('Image', { png: Schema.Uint8Array, extents: Box }),
    Schema.TaggedStruct('Svg', { document: Schema.String, glyph: Schema.Natural }),
]);
const Child = Schema.suspend((): Schema.Codec<Paint, Tree<'Encoded'>> => Paint);
const Paint = Object.assign(
    Schema.Union([Fill, Schema.TaggedStruct('Glyph', { path: Path, child: Child }), Schema.TaggedStruct('Clip', { box: Box, child: Child }), Schema.TaggedStruct('Transform', { matrix: Transform, child: Child }), Schema.TaggedStruct('Group', { mode: Mode, children: Schema.Array(Child) })]).pipe(
        Schema.toTaggedUnion('_tag'),
    ),
    {
        of: Effect.fnUntraced(function* (face: Face, glyph: number, { palette, foreground, font = face.font }: { readonly palette?: Parameters<Face['palettes']['select']>[0]; readonly foreground: Color; readonly font?: Face['font'] }) {
            const document = yield* Option.liftPredicate(glyph, (id) => !font.face.glyphHasColorPaint(id) && Array.isArrayEmpty(font.face.getGlyphColorLayers(id))).pipe(
                Option.flatMapNullishOr((id) => font.face.glyphSvg(id)),
                Option.map((stored) =>
                    Effect.tryPromise({
                        try: () => new Response([0x1f, 0x8b, 0x08].every((byte, index) => stored[index] === byte) ? new Blob([stored.slice()]).stream().pipeThrough(new DecompressionStream('gzip')) : stored.slice()).text(),
                        catch: TypographyError.from({ _tag: 'Unreadable' }, `SVG document of glyph ${glyph} in ${face.name()}`),
                    }),
                ),
                Effect.transposeOption,
            );
            const painting = new Painting({ face, font, glyph, colors: face.palettes.select(palette), foreground, document, steps: [] });
            return font.paintGlyphOrFail(glyph, PAINTER, painting) ? painting.paint() : Option.none();
        }),
    },
);
const Step = Data.taggedEnum<Step>();

class Painting extends Data.Class<{ readonly face: Face; readonly font: Face['font']; readonly glyph: number; readonly colors: readonly Color[]; readonly foreground: Color; readonly document: Option.Option<string>; readonly steps: Step[] }> {
    static readonly record = (data: unknown, step: (painting: Painting) => Step): void => {
        if (data instanceof Painting) {
            data.take(step(data));
        }
    };

    take(step: Step) {
        this.steps.push(step);
        return true;
    }
    point(x: number, y: number) {
        return Point.of(this.face.em(x), this.face.em(y));
    }
    box(bounds: Record.ReadonlyRecord<'minX' | 'minY' | 'maxX' | 'maxY', number>) {
        return Box.fromBounds(Record.map(bounds, (units) => this.face.em(units)));
    }
    color(isForeground: boolean, { red, green, alpha }: ColorStop['color']) {
        const base = isForeground ? this.foreground : Option.getOrElse(Array.get(this.colors, red | (green << DEPTH)), () => Color.of(Color.gamuts.sRGB.space, [0, 0, 0], 0));
        return base.withAlpha(((base.alpha ?? 0) * alpha) / CHANNEL);
    }
    line({ extend, colorStops }: ColorLine) {
        return {
            extend: named(PaintExtend, extend, 'PAD'),
            stops: Array.sortWith(
                colorStops.map(({ offset, isForeground, color }) => ({ offset, color: this.color(isForeground, color) })),
                Struct.get('offset'),
                Order.Number,
            ),
        };
    }
    paint() {
        return layer(
            Array.headNonEmpty(
                Array.reduce(this.steps, Array.of<Frame>({ wrap: layer, children: [] }), (stack: Array.NonEmptyReadonlyArray<Frame>, step) =>
                    Step.$match(step, {
                        Open: ({ wrap }) => Array.prepend(stack, { wrap, children: [] }),
                        Draw: ({ paint }) => adopt(stack, [paint]),
                        Close: ({ wrap }) => {
                            const [top, ...rest] = stack;
                            return Array.isArrayNonEmpty(rest) ? adopt(rest, Option.toArray(Option.getOrElse(wrap, () => top.wrap)(top.children))) : stack;
                        },
                    }),
                ),
            ).children,
        );
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class Painter extends PaintFuncs {
    constructor() {
        super();
        this.setPushTransformFunc((xx, yx, xy, yy, dx, dy, data) =>
            Painting.record(data, ({ face }) => {
                const matrix = Transform.make({ a: xx, b: yx, c: xy, d: yy, e: face.em(dx), f: face.em(dy) });
                return Step.Open({ wrap: Equal.equals(matrix, IDENTITY) ? layer : frame((child) => Paint.cases.Transform.make({ matrix, child })) });
            }),
        );
        this.setPushClipGlyphFunc((glyph, _font, data) => Painting.record(data, ({ font }) => Step.Open({ wrap: frame((child) => Paint.cases.Glyph.make({ path: Outline.glyph({ font }, glyph), child })) })));
        this.setPushClipRectangleFunc((minX, minY, maxX, maxY, data) => Painting.record(data, (painting) => Step.Open({ wrap: frame((child) => Paint.cases.Clip.make({ box: painting.box({ minX, minY, maxX, maxY }), child })) })));
        this.setPushGroupFunc((data) => Painting.record(data, () => Step.Open({ wrap: layer })));
        this.setPopTransformFunc((data) => Painting.record(data, () => Step.Close({ wrap: Option.none() })));
        this.setPopClipFunc((data) => Painting.record(data, () => Step.Close({ wrap: Option.none() })));
        this.setPopGroupFunc((mode, data) => Painting.record(data, () => Step.Close({ wrap: Option.some((children) => Option.some(Paint.cases.Group.make({ mode: named(PaintCompositeMode, mode, 'CLEAR'), children }))) })));
        this.setColorFunc((isForeground, color, data) => Painting.record(data, (painting) => Step.Draw({ paint: Paint.cases.Solid.make({ color: painting.color(isForeground, color) }) })));
        this.setLinearGradientFunc((line, x0, y0, x1, y1, x2, y2, data) => Painting.record(data, (painting) => Step.Draw({ paint: Paint.cases.Linear.make({ ...painting.line(line), start: painting.point(x0, y0), end: painting.point(x1, y1), rotation: painting.point(x2, y2) }) })));
        this.setRadialGradientFunc((line, x0, y0, r0, x1, y1, r1, data) =>
            Painting.record(data, (painting) => Step.Draw({ paint: Paint.cases.Radial.make({ ...painting.line(line), inner: { center: painting.point(x0, y0), radius: painting.face.em(r0) }, outer: { center: painting.point(x1, y1), radius: painting.face.em(r1) } }) })),
        );
        this.setSweepGradientFunc((line, x0, y0, start, end, data) => Painting.record(data, (painting) => Step.Draw({ paint: Paint.cases.Sweep.make({ ...painting.line(line), center: painting.point(x0, y0), start, end }) })));
        this.setImageFunc(
            (image, _width, _height, format, extents, data) =>
                data instanceof Painting &&
                Record.get(IMAGES, format).pipe(
                    Option.flatMap((decode) => decode(data, image, Option.fromUndefinedOr(extents))),
                    Option.exists((paint) => data.take(Step.Draw({ paint }))),
                ),
        );
        this.setCustomPaletteColorFunc((index) => ({ red: index & CHANNEL, green: (index >> DEPTH) & CHANNEL, blue: 0, alpha: CHANNEL }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const named = <const K extends string>(table: Record.ReadonlyRecord<K, number>, value: number, unrecognized: NoInfer<K>): K =>
    Option.getOrElse(
        Array.findFirst(Struct.keys(table), (name) => table[name] === value),
        () => unrecognized,
    );
const layer: Wrap = (children) => Option.map(Array.head(children), (first) => (children.length === 1 ? first : Paint.cases.Group.make({ mode: 'SRC_OVER', children })));
const frame =
    (make: (child: Paint) => Paint): Wrap =>
    (children) =>
        Option.map(layer(children), make);
const adopt = ([top, ...rest]: Array.NonEmptyReadonlyArray<Frame>, paints: readonly Paint[]): Array.NonEmptyReadonlyArray<Frame> => [{ ...top, children: [...top.children, ...paints] }, ...rest];
const IMAGES: Record.ReadonlyRecord<string, (painting: Painting, image: Uint8Array, extents: Option.Option<GlyphExtents>) => Option.Option<Paint>> = {
    'png ': (painting, image, extents) => Option.map(extents, ({ xBearing, yBearing, width, height }) => Paint.cases.Image.make({ png: image.slice(), extents: painting.box({ minX: xBearing, minY: yBearing + height, maxX: xBearing + width, maxY: yBearing }) })),
    'svg ': (painting) => Option.map(painting.document, (document) => Paint.cases.Transform.make({ matrix: Transform.make({ ...IDENTITY, a: painting.face.em(1), d: -painting.face.em(1) }), child: Paint.cases.Svg.make({ document, glyph: painting.glyph }) })),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const PAINTER = new Painter();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paint };
