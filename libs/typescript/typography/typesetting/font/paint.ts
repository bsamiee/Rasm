import { Color } from '@rasm/color/color';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Chunk, Data, Effect, Equal, Option, Order, Record, Schema, Struct } from 'effect';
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
type Frames = Array.NonEmptyReadonlyArray<{ readonly wrap: Wrap; readonly children: Chunk.Chunk<Paint> }>;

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
            const painting = new Painting({ face, font, glyph, colors: face.palettes.select(palette), foreground, document });
            return font.paintGlyphOrFail(glyph, PAINTER, painting) ? painting.paint() : Option.none();
        }),
    },
);
class Painting extends Data.Class<{ readonly face: Face; readonly font: Face['font']; readonly glyph: number; readonly colors: readonly Color[]; readonly foreground: Color; readonly document: Option.Option<string> }> {
    readonly #steps: ((stack: Frames) => Frames)[] = [];

    static readonly record = (data: unknown, capture: (painting: Painting) => void): void => (data instanceof Painting ? capture(data) : undefined);
    open(wrap: Wrap) {
        this.#steps.push((stack) => Array.prepend(stack, { wrap, children: Chunk.empty() }));
    }
    close(wrap?: Wrap) {
        this.#steps.push((stack) => {
            const [top, ...rest] = stack;
            return Array.match(rest, { onEmpty: () => stack, onNonEmpty: (parent) => top.children.pipe(Chunk.toReadonlyArray, wrap ?? top.wrap, Option.match({ onNone: () => parent, onSome: (paint) => adopt(parent, paint) })) });
        });
    }
    draw(paint: Paint) {
        this.#steps.push((stack) => adopt(stack, paint));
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
            extend: extendName(extend),
            stops: Array.sortWith(
                colorStops.map(({ offset, isForeground, color }) => ({ offset, color: this.color(isForeground, color) })),
                Struct.get('offset'),
                Order.Number,
            ),
        };
    }
    paint() {
        const [root] = this.#steps.reduce<Frames>((stack, step) => step(stack), [{ wrap: layer, children: Chunk.empty() }]);
        return root.children.pipe(Chunk.toReadonlyArray, layer);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class Painter extends PaintFuncs {
    constructor() {
        super();
        this.setPushTransformFunc((xx, yx, xy, yy, dx, dy, data) =>
            Painting.record(data, (painting) => {
                const matrix = Transform.make({ a: xx, b: yx, c: xy, d: yy, e: painting.face.em(dx), f: painting.face.em(dy) });
                painting.open(Equal.equals(matrix, IDENTITY) ? layer : frame((child) => Paint.cases.Transform.make({ matrix, child })));
            }),
        );
        this.setPushClipGlyphFunc((glyph, _font, data) => Painting.record(data, (painting) => painting.open(frame((child) => Paint.cases.Glyph.make({ path: Outline.glyph({ font: painting.font }, glyph), child })))));
        this.setPushClipRectangleFunc((minX, minY, maxX, maxY, data) => Painting.record(data, (painting) => painting.open(frame((child) => Paint.cases.Clip.make({ box: painting.box({ minX, minY, maxX, maxY }), child })))));
        this.setPushGroupFunc((data) => Painting.record(data, (painting) => painting.open(layer)));
        this.setPopTransformFunc((data) => Painting.record(data, (painting) => painting.close()));
        this.setPopClipFunc((data) => Painting.record(data, (painting) => painting.close()));
        this.setPopGroupFunc((mode, data) => Painting.record(data, (painting) => painting.close((children) => Option.some(Paint.cases.Group.make({ mode: compositeName(mode), children })))));
        this.setColorFunc((isForeground, color, data) => Painting.record(data, (painting) => painting.draw(Paint.cases.Solid.make({ color: painting.color(isForeground, color) }))));
        this.setLinearGradientFunc((line, x0, y0, x1, y1, x2, y2, data) => Painting.record(data, (painting) => painting.draw(Paint.cases.Linear.make({ ...painting.line(line), start: painting.point(x0, y0), end: painting.point(x1, y1), rotation: painting.point(x2, y2) }))));
        this.setRadialGradientFunc((line, x0, y0, r0, x1, y1, r1, data) =>
            Painting.record(data, (painting) => painting.draw(Paint.cases.Radial.make({ ...painting.line(line), inner: { center: painting.point(x0, y0), radius: painting.face.em(r0) }, outer: { center: painting.point(x1, y1), radius: painting.face.em(r1) } }))),
        );
        this.setSweepGradientFunc((line, x0, y0, start, end, data) => Painting.record(data, (painting) => painting.draw(Paint.cases.Sweep.make({ ...painting.line(line), center: painting.point(x0, y0), start, end }))));
        this.setImageFunc(
            (image, _width, _height, format, extents, data) =>
                data instanceof Painting &&
                Record.get(IMAGES, format).pipe(
                    Option.flatMap((decode) => decode(data, image, Option.fromUndefinedOr(extents))),
                    Option.exists((paint) => {
                        data.draw(paint);
                        return true;
                    }),
                ),
        );
        this.setCustomPaletteColorFunc((index) => ({ red: index & CHANNEL, green: (index >> DEPTH) & CHANNEL, blue: 0, alpha: CHANNEL }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameOf = <const K extends string>(table: Record.ReadonlyRecord<K, number>, fallback: NoInfer<K>) => {
    const names = new Map(Struct.keys(table).map((name) => [table[name], name] as const));
    return (value: number): K => names.get(value) ?? fallback;
};
const extendName = nameOf(PaintExtend, 'PAD');
const compositeName = nameOf(PaintCompositeMode, 'CLEAR');
const layer: Wrap = (children) => Option.map(Array.head(children), (first) => (children.length === 1 ? first : Paint.cases.Group.make({ mode: 'SRC_OVER', children })));
const frame =
    (make: (child: Paint) => Paint): Wrap =>
    (children) =>
        Option.map(layer(children), make);
const adopt = ([top, ...rest]: Frames, paint: Paint): Frames => [{ ...top, children: Chunk.append(top.children, paint) }, ...rest];
const IMAGES: Record.ReadonlyRecord<string, (painting: Painting, image: Uint8Array, extents: Option.Option<GlyphExtents>) => Option.Option<Paint>> = {
    'png ': (painting, image, extents) => Option.map(extents, ({ xBearing, yBearing, width, height }) => Paint.cases.Image.make({ png: image.slice(), extents: painting.box({ minX: xBearing, minY: yBearing + height, maxX: xBearing + width, maxY: yBearing }) })),
    'svg ': (painting) => Option.map(painting.document, (document) => Paint.cases.Transform.make({ matrix: Transform.make({ ...IDENTITY, a: painting.face.em(1), d: -painting.face.em(1) }), child: Paint.cases.Svg.make({ document, glyph: painting.glyph }) })),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const PAINTER = new Painter();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paint };
