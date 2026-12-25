import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Transform } from '@rasm/vector/primitives/transform';
import { Region } from '@rasm/vector/region';
import { Array, Match, Number, Option, Result, Struct } from 'effect';
import type { tiny_skia, usvg } from 'resvg-napi';
import { nodeExtent } from 'resvg-napi/helpers';
import { IconographyError } from '#/errors';
import { Ink } from '#/rendering/ink';
import type { Master } from '#/source/master';

// --- [VALUES] --------------------------------------------------------------------------

const ARC_TOLERANCE = 0.1;
const FILL_RULES = { nonZero: 'nonzero', evenOdd: 'evenodd' } as const satisfies Record<usvg.FillRule, typeof Path.FillRule.Type>;
const JOINS: Partial<Record<usvg.LineJoin, (stroke: { readonly limit: number }) => typeof Path.Join.Type>> = { miter: Path.Join.cases.Miter.make, round: () => Path.Join.cases.Round.make({}), bevel: () => Path.Join.cases.Bevel.make({}) };
const ORDER = { fillAndStroke: ['fill', 'stroke'], strokeAndFill: ['stroke', 'fill'] } as const satisfies Record<usvg.PaintOrder, readonly ('fill' | 'stroke')[]>;

// --- [TYPES] ---------------------------------------------------------------------------

type Layers = Result.Result<readonly (typeof Ink.Layer.Type)[], IconographyError>;
type Scope = { readonly chain: readonly Transform[]; readonly opacity: number; readonly clips: readonly Region[]; readonly surface: (typeof Ink.Layer.cases)['Fill' | 'Text']; readonly paintOf: (color: usvg.Color) => typeof Ink.Paint.Type; readonly isExact: boolean; readonly subject: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const inkFromUsvg = (tree: usvg.Tree, master: Master, { paintOf, isExact }: Pick<Scope, 'paintOf' | 'isExact'>): Result.Result<Ink, IconographyError> => {
    using size = tree.size();
    using root = tree.root();
    return master.design({ width: size.width(), height: size.height() }).pipe(
        Result.fromOption(() => IconographyError.of({ _tag: 'Render' }, master.subject)),
        Result.flatMap((design) => groupLayers(root, { chain: [design], opacity: 1, clips: [], surface: Ink.Layer.cases.Fill, paintOf, isExact, subject: master.subject })),
        Result.map((layers) => Ink.make({ canvas: master.viewBox, layers, tolerance: ARC_TOLERANCE })),
    );
};

const groupLayers = (group: usvg.Group, scope: Scope): Layers => {
    using resources = new DisposableStack();
    const effects = [...Array.fromNullishOr(resources.use(group.mask())).map(() => 'mask'), ...group.filters().map((filter) => resources.adopt('filter', () => filter.dispose()))];
    const refuseFirst = (variants: readonly string[]) => Array.match(variants, { onEmpty: () => Result.void, onNonEmpty: ([variant]) => Result.fail(IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant }, scope.subject)) });
    return Result.gen(function* () {
        yield* refuseFirst(effects);
        const clips = yield* clipsOf(resources.use(group.clipPath()), group, scope);
        const childScope = { ...scope, opacity: scope.opacity * group.opacity(), clips: [...scope.clips, ...clips] };
        const children = group
            .children()
            .map((child) => resources.adopt(child, ({ value }) => value.dispose()))
            .map(
                Match.type<usvg.Node>().pipe(
                    Match.withReturnType<Layers>(),
                    Match.discriminatorsExhaustive('kind')({
                        group: ({ value }) => groupLayers(value, childScope),
                        image: (image) => Result.succeed(pictureLayers(image, childScope)),
                        text: ({ value }) => groupLayers(resources.use(value.flattened()), { ...childScope, surface: Ink.Layer.cases.Text }),
                        path: ({ value }) => (value.isVisible() ? pathLayers(value, childScope) : Result.succeed([])),
                    }),
                ),
            );
        const layers = Array.flatten(yield* Result.all(children));
        yield* refuseFirst(scope.isExact ? losses(group, layers) : []);
        return layers;
    });
};

const losses = (group: usvg.Group, layers: readonly (typeof Ink.Layer.Type)[]): readonly string[] => {
    const regions = group.opacity() < 1 ? layers.map((layer) => Ink.regionOf(layer)) : [];
    const unionArea = Region.unionAll(regions).area();
    const overlap = Number.sumAll(regions.map((region) => region.area())) - unionArea;
    return [
        ...(group.blendMode() === 'normal' ? [] : ['blend']),
        ...layers
            .map(({ paint }) => paint)
            .filter(Ink.Paint.guards.Server)
            .map(Struct.get('kind')),
        ...(overlap > Path.Tolerance.binary32(unionArea) ? ['opacity'] : []),
    ];
};

const pictureLayers = (image: Extract<usvg.Node, { readonly kind: 'image' }>, { chain, clips, opacity }: Scope): readonly (typeof Ink.Layer.Type)[] =>
    Array.fromNullishOr(nodeExtent(image)).map(({ x, y, width, height }) => {
        const region = Region.of(transformPath(Path.fromShape(Path.Shape.cases.Rect.make({ x, y, width, height })), chain));
        return Ink.Layer.cases.Fill.make({ region: clipRegion(region, clips), paint: Ink.Paint.cases.Server.make({ kind: 'image' }), opacity });
    });

const transformPath = (geometry: Path, chain: readonly Transform[]): Path => geometry.map((point) => chain.reduce((position, matrix) => matrix.apply(position), point));

const clipRegion = (region: Region, clips: readonly Region[]): Region => Array.match(clips, { onEmpty: () => region, onNonEmpty: (all) => region.combine(all, 'intersection') });

const clipsOf = (clip: usvg.ClipPath | null, owner: usvg.Group, scope: Scope): Result.Result<readonly Region[], IconographyError> => {
    using resources = new DisposableStack();
    return Option.match(Option.fromNullOr(clip), {
        onNone: () => Result.succeed([]),
        onSome: (clipPath) =>
            Result.gen(function* () {
                const chain = [transformOf(resources.use(clipPath.transform())), transformOf(resources.use(owner.absTransform())), ...scope.chain];
                const layers = yield* groupLayers(resources.use(clipPath.root()), { ...scope, chain, opacity: 1, clips: [], surface: Ink.Layer.cases.Fill, isExact: false });
                return [Region.unionAll(layers.map((layer) => Ink.regionOf(layer))), ...(yield* clipsOf(resources.use(clipPath.clipPath()), owner, scope))];
            }),
    });
};

const pathLayers = (path: usvg.Path, scope: Scope): Layers => {
    using resources = new DisposableStack();
    const chain = [transformOf(resources.use(path.absTransform())), ...scope.chain];
    const local = Path.fromCommands(path.data().map(commandOf));
    const readPaint = ({ paint, opacity }: usvg.Fill | usvg.Stroke) => ({ paint: paint.type === 'color' ? scope.paintOf(paint.value) : Ink.Paint.cases.Server.make({ kind: resources.adopt(paint.type, () => paint.value.dispose()) }), opacity: opacity * scope.opacity });
    const surface = (region: Region, style: usvg.Fill | usvg.Stroke) => scope.surface.make({ region: clipRegion(region, scope.clips), ...readPaint(style) });
    const uniform = scope.surface === Ink.Layer.cases.Fill && scope.clips.length === 0 ? Option.all(chain.map(uniformScale)).pipe(Option.map(Number.multiplyAll)) : Option.none();
    const strokeLayer = (style: usvg.Stroke) =>
        Result.map(
            Result.fromNullishOr(JOINS[style.linejoin], () => IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: style.linejoin }, scope.subject)),
            (join) => {
                const pen = Stroke.make({
                    width: style.width,
                    cap: style.linecap,
                    join: join({ limit: style.miterlimit }),
                    pattern: Option.fromNullOr(style.dasharray).pipe(Option.filter(Array.isArrayNonEmpty), Option.match({ onNone: () => Stroke.Dash.cases.Solid.make({}), onSome: (array) => Stroke.Dash.cases.Dashed.make({ array, offset: style.dashoffset }) })),
                }).scale(Option.getOrElse(uniform, () => 1));
                return Option.match(uniform, {
                    onSome: () => Ink.Layer.cases.Stroke.make({ path: transformPath(local, chain), stroke: pen, ...readPaint(style) }),
                    onNone: () => {
                        const outline = pen.outline(local);
                        return surface(Region.of(transformPath(outline.path, chain), outline.fillRule), style);
                    },
                });
            },
        );
    return Option.fromNullOr(resources.use(path.stroke())).pipe(
        Result.transposeMapOption(strokeLayer),
        Result.map((stroke) => {
            const layers = { stroke, fill: Option.map(Option.fromNullOr(resources.use(path.fill())), (style) => surface(Region.of(transformPath(local, chain), FILL_RULES[style.rule]), style)) };
            return ORDER[path.paintOrder()].flatMap((role) => Option.toArray(layers[role]));
        }),
    );
};

const transformOf = (matrix: tiny_skia.Transform): Transform => Transform.make(Struct.renameKeys(matrix.toObject(), { sx: 'a', ky: 'b', kx: 'c', sy: 'd', tx: 'e', ty: 'f' }));

const uniformScale = ({ a, b, c, d }: Transform): Option.Option<number> => (a * a + b * b === c * c + d * d && a * c + b * d === 0 ? Option.some(Math.hypot(a, b)) : Option.none());

const commandOf = Match.type<tiny_skia.PathSegment>().pipe(
    Match.discriminatorsExhaustive('type')({
        moveTo: ({ value }) => Path.Command.Move({ to: value }),
        lineTo: ({ value }) => Path.Command.Line({ to: value }),
        quadTo: ({ value: [control, to] }) => Path.Command.Quadratic({ control, to }),
        cubicTo: ({ value: [control1, control2, to] }) => Path.Command.Cubic({ control1, control2, to }),
        close: () => Path.Command.Close(),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { inkFromUsvg };
