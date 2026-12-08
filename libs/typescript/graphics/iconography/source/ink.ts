import { Color } from '@rasm/color/color';
import { Box } from '@rasm/vector/box';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/point';
import { Region } from '@rasm/vector/region';
import { Stroke } from '@rasm/vector/stroke';
import { Transform } from '@rasm/vector/transform';
import { Array, Function, Match, Number, Option, Predicate, Result, Schema, String, Struct } from 'effect';
import type { Xml } from 'effect/encoding';
import type { tiny_skia, usvg } from 'resvg-napi';
import { IconographyError } from '#/errors';
import { Theme } from '#/rendition/theme';
import { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

type Scope = {
    readonly chain: readonly Transform[];
    readonly opacity: number;
    readonly clips: readonly Region[];
    readonly surface: 'Fill' | 'Text';
    readonly paint: (paint: usvg.Paint) => typeof Paint.Type;
    readonly subject: string;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const BINARY32_UNIT_ROUNDOFF = 2 ** -24;
const CURRENT_COLOR = 'currentColor';
const SERVERS = ['linearGradient', 'radialGradient', 'pattern'] as const satisfies readonly Exclude<usvg.Paint['type'], 'color'>[];
const FILL_RULES = { nonZero: 'nonzero', evenOdd: 'evenodd' } as const satisfies Record<usvg.FillRule, typeof Path.FillRule.Type>;
const ORDER = { fillAndStroke: ['fill', 'stroke'], strokeAndFill: ['stroke', 'fill'] } as const satisfies Record<usvg.PaintOrder, readonly ('fill' | 'stroke')[]>;

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Paint = Schema.TaggedUnion({
    Current: {},
    Part: { name: Theme.Finding.cases.Contrast.fields.part.value },
    Fixed: { color: Color },
    Server: { kind: Schema.Literals(SERVERS) },
});

const Layer = Schema.TaggedUnion({
    Fill: { region: Region, paint: Paint, opacity: Unit },
    Stroke: { path: Path, stroke: Stroke, paint: Paint, opacity: Unit },
    Text: { region: Region, paint: Paint, opacity: Unit },
});

class Extent extends Schema.Opaque<Extent>()(Schema.Struct({ bounds: Box, centroid: Point, radius: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)) })) {}

class Ink extends Schema.Class<Ink, { readonly brand: unique symbol }>('Ink')({
    canvas: Box.check(Schema.makeFilter((box) => !box.isEmpty, { expected: 'a canvas of positive width and height' })),
    layers: Schema.Array(Layer),
}) {
    // --- [SCHEMAS]

    static readonly Paint = Paint;
    static readonly Layer = Layer;
    static readonly Extent = Extent;

    // --- [CONSTRUCTORS]

    static readonly fromTree = (tree: usvg.Tree, master: Master, paint: Scope['paint']): Result.Result<Ink, IconographyError> =>
        Result.gen(function* () {
            const subject = Master.subject(master);
            using size = tree.size();
            using root = tree.root();
            const design = yield* Transform.viewport(master.viewBox, { width: size.width(), height: size.height() }, Option.getOrUndefined(master.preserveAspectRatio)).pipe(
                Option.flatMap((viewport) => viewport.inverse()),
                Result.fromOption(() => IconographyError.of({ _tag: 'Render' }, subject)()),
            );
            return Ink.make({ canvas: master.viewBox, layers: yield* groupLayers(root, { chain: [design], opacity: 1, clips: [], surface: 'Fill', paint, subject }) });
        });

    // --- [MEASUREMENTS]

    outline(): Region {
        return outlined(this);
    }
    extent(): Option.Option<Extent> {
        const outline = this.outline();
        return Option.all({ bounds: outline.bounds(), moments: outline.moments() }).pipe(
            Option.map(({ bounds, moments: { centroid } }) => ({
                bounds,
                centroid,
                radius: Number.ReducerMax.combineAll(
                    outline.path
                        .flatten(Number.ReducerMax.combineAll([bounds.minX, bounds.minY, bounds.maxX, bounds.maxY].map(Math.abs)) * BINARY32_UNIT_ROUNDOFF)
                        .toPolygons()
                        .flat()
                        .map((point) => Point.distance(centroid, point)),
                ),
            })),
        );
    }
    density(): number {
        return this.outline().area() / this.canvas.area;
    }

    // --- [TRANSFORMS]

    filled(): Ink {
        return strokesMapped(this, ({ path, stroke, paint, opacity }) => Layer.cases.Fill.make({ region: stroke.outline(path), paint, opacity }));
    }
    mapStrokes(f: (stroke: Stroke) => Stroke): Ink {
        return strokesMapped(this, Struct.evolve({ stroke: f }));
    }

    // --- [SERIALIZATION]

    toSvg({ precision }: { readonly precision?: number } = {}): Xml.Element {
        return { name: 'svg', attributes: { xmlns: 'http://www.w3.org/2000/svg', viewBox: this.canvas.toViewBox() }, children: this.layers.map((layer) => element(layer, precision)) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const regionOf = (layer: typeof Layer.Type): Region =>
    Match.value(layer).pipe(
        Match.tag('Stroke', ({ path, stroke }) => stroke.outline(path)),
        Match.orElse(({ region }) => region),
    );

const union = (regions: readonly Region[]): Region => Array.match(regions, { onEmpty: () => Region.of(Path.empty), onNonEmpty: (all) => Region.of(Path.empty).combine(all, 'union') });

const outlined = Function.memoize((ink: Ink): Region => union(ink.layers.map(regionOf)));

const strokesMapped = (ink: Ink, f: (layer: typeof Layer.cases.Stroke.Type) => typeof Layer.Type): Ink =>
    Ink.make({
        canvas: ink.canvas,
        layers: ink.layers.map((layer): typeof Layer.Type =>
            Match.value(layer).pipe(
                Match.tag('Stroke', f),
                Match.orElse((other) => other),
            ),
        ),
    });

const painted = (property: 'fill' | 'stroke', paint: typeof Paint.Type): Record<string, string> =>
    Match.value(paint).pipe(
        Match.tag('Part', ({ name }) => ({ [property]: CURRENT_COLOR, class: name })),
        Match.tag('Fixed', ({ color }) => ({ [property]: Theme.paint(color) })),
        Match.orElse(() => ({ [property]: CURRENT_COLOR })),
    );

const element = (layer: typeof Layer.Type, precision: number | undefined): Xml.Element =>
    Match.value(layer).pipe(
        Match.tag('Stroke', ({ path, stroke, paint, opacity }) =>
            Result.match(Schema.encodeResult(Stroke.Attributes)(stroke), {
                onSuccess: (attributes) => ({ name: 'path', attributes: { d: path.toSvg(precision), fill: 'none', ...painted('stroke', paint), ...attributes, opacity: `${opacity}` }, children: [] }),
                onFailure: () => element(Layer.cases.Fill.make({ region: stroke.outline(path), paint, opacity }), precision),
            }),
        ),
        Match.orElse(({ region, paint, opacity }) => ({ name: 'path', attributes: { d: region.path.toSvg(precision), 'fill-rule': region.fillRule, ...painted('fill', paint), opacity: `${opacity}` }, children: [] })),
    );

const transformOf = (matrix: tiny_skia.Transform): Transform => Transform.make(Struct.renameKeys(matrix.toObject(), { sx: 'a', ky: 'b', kx: 'c', sy: 'd', tx: 'e', ty: 'f' }));

const commandOf = Match.type<tiny_skia.PathSegment>().pipe(
    Match.discriminatorsExhaustive('type')({
        moveTo: ({ value }) => Path.Command.Move({ to: value }),
        lineTo: ({ value }) => Path.Command.Line({ to: value }),
        quadTo: ({ value: [control, to] }) => Path.Command.Quad({ control, to }),
        cubicTo: ({ value: [control1, control2, to] }) => Path.Command.Cubic({ control1, control2, to }),
        close: () => Path.Command.Close(),
    }),
);

const strokeOf = (style: usvg.Stroke, scale: number, subject: string): Result.Result<Stroke, IconographyError> =>
    Schema.decodeUnknownResult(Path.Join)({ _tag: String.capitalize(style.linejoin), limit: style.miterlimit }).pipe(
        Result.mapError(IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: style.linejoin }, subject)),
        Result.map((join) =>
            Stroke.make({
                width: style.width * scale,
                cap: style.linecap,
                join,
                pattern: Option.fromNullOr(style.dasharray).pipe(
                    Option.filter(Array.isArrayNonEmpty),
                    Option.match({
                        onNone: () => Stroke.Dash.cases.Solid.make({}),
                        onSome: (array) => Stroke.Dash.cases.Dashed.make({ array: Array.map(array, (length) => length * scale), offset: style.dashoffset * scale }),
                    }),
                ),
            }),
        ),
    );

const clipsOf = (clip: usvg.ClipPath, owner: usvg.Group, scope: Scope): Result.Result<readonly Region[], IconographyError> =>
    Result.gen(function* () {
        const drawn = yield* groupLayers(clip.root(), { ...scope, chain: [transformOf(clip.transform()), transformOf(owner.absTransform()), ...scope.chain], opacity: 1, clips: [], surface: 'Fill' });
        const nested = yield* Option.match(Option.fromNullOr(clip.clipPath()), { onNone: () => Result.succeed([]), onSome: (inner) => clipsOf(inner, owner, scope) });
        return [union(drawn.map(regionOf)), ...nested];
    });

const groupLayers = (group: usvg.Group, scope: Scope): Result.Result<readonly (typeof Layer.Type)[], IconographyError> =>
    Result.gen(function* () {
        yield* Result.liftPredicate(group.mask(), Predicate.isNull, () => IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: 'mask' }, scope.subject)());
        yield* Result.liftPredicate(group.filters(), Array.isReadonlyArrayEmpty, () => IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: 'filter' }, scope.subject)());
        const clips = yield* Option.match(Option.fromNullOr(group.clipPath()), { onNone: () => Result.succeed([]), onSome: (clip) => clipsOf(clip, group, scope) });
        const inner: Scope = { ...scope, opacity: scope.opacity * group.opacity(), clips: [...scope.clips, ...clips] };
        const nested = yield* Result.all(
            group.children().map(
                Match.type<usvg.Node>().pipe(
                    Match.discriminatorsExhaustive('kind')({
                        group: ({ value }) => groupLayers(value, inner),
                        image: () => Result.succeed([]),
                        text: ({ value }) => groupLayers(value.flattened(), { ...inner, surface: 'Text' }),
                        path: ({ value }) =>
                            value.isVisible()
                                ? Result.gen(function* () {
                                      const chain = [transformOf(value.absTransform()), ...inner.chain];
                                      const local = Path.fromCommands(value.data().map(commandOf));
                                      const place = (geometry: Path): Path => chain.reduce((placed, matrix) => placed.transform(matrix), geometry);
                                      const surface = (region: Region, paint: usvg.Paint, opacity: number): typeof Layer.Type =>
                                          Layer.cases[inner.surface].make({
                                              region: Array.match(inner.clips, { onEmpty: () => region, onNonEmpty: (all) => region.combine(all, 'intersection') }),
                                              paint: inner.paint(paint),
                                              opacity: opacity * inner.opacity,
                                          });
                                      const scale = Option.all(chain.map((matrix) => Option.liftPredicate(matrix, ({ a, b, c, d }) => a * a + b * b === c * c + d * d && a * c + b * d === 0).pipe(Option.map(({ a, b }) => Math.hypot(a, b)))));
                                      const stroke = yield* Option.match(Option.fromNullOr(value.stroke()), {
                                          onNone: () => Result.succeedNone,
                                          onSome: (style) =>
                                              Match.value({ surface: inner.surface, clips: inner.clips, scale }).pipe(
                                                  Match.when({ surface: 'Fill', clips: Array.isReadonlyArrayEmpty, scale: Option.isSome }, (matched) =>
                                                      strokeOf(style, Number.multiplyAll(matched.scale.value), inner.subject).pipe(Result.map((placed) => Option.some(Layer.cases.Stroke.make({ path: place(local), stroke: placed, paint: inner.paint(style.paint), opacity: style.opacity * inner.opacity })))),
                                                  ),
                                                  Match.orElse(() =>
                                                      strokeOf(style, 1, inner.subject).pipe(
                                                          Result.map((own) => {
                                                              const outline = own.outline(local);
                                                              return Option.some(surface(Region.of(place(outline.path), outline.fillRule), style.paint, style.opacity));
                                                          }),
                                                      ),
                                                  ),
                                              ),
                                      });
                                      const roles = { fill: Option.map(Option.fromNullOr(value.fill()), (fill) => surface(Region.of(place(local), FILL_RULES[fill.rule]), fill.paint, fill.opacity)), stroke };
                                      return ORDER[value.paintOrder()].flatMap((role) => Option.toArray(roles[role]));
                                  })
                                : Result.succeed([]),
                    }),
                ),
            ),
        );
        return nested.flat();
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ink };
