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
type Scope = { readonly transform: Transform; readonly opacity: number; readonly clips: readonly Region[]; readonly surface: (typeof Ink.Layer.cases)['Fill' | 'Text']; readonly paintOf: (color: usvg.Color) => typeof Ink.Paint.Type; readonly isExact: boolean; readonly subject: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const inkFromUsvg = (root: usvg.Group, master: Master, design: Option.Option<Transform>, options: Pick<Scope, 'paintOf' | 'isExact'>): Result.Result<Ink, IconographyError> =>
    design.pipe(
        Result.fromOption(() => IconographyError.of({ _tag: 'Render' }, master.subject)),
        Result.flatMap((transform) => groupLayers(root, { transform, opacity: 1, clips: [], surface: Ink.Layer.cases.Fill, ...options, subject: master.subject })),
        Result.map((layers) => Ink.make({ canvas: master.viewBox, layers, tolerance: ARC_TOLERANCE })),
    );

// --- [LAYERS]

const groupLayers = (group: usvg.Group, scope: Scope): Layers => {
    using resources = new DisposableStack();
    const refuse = (variant: string | undefined) => (variant === undefined ? Result.void : Result.fail(IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant }, scope.subject)));
    return Result.gen(function* () {
        yield* resources.use(group.mask()) === null ? Result.void : refuse('mask');
        const filters = group.filters().map((filter) => resources.adopt('filter', () => filter.dispose()));
        yield* refuse(filters[0]);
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
        yield* scope.isExact && group.blendMode() !== 'normal' ? refuse('blend') : Result.void;
        yield* scope.isExact ? refuse(layers.values().map(Struct.get('paint')).find(Ink.Paint.guards.Server)?.kind) : Result.void;
        yield* scope.isExact && group.opacity() < 1 && layers.length > 1 && overlaps(layers) ? refuse('opacity') : Result.void;
        return layers;
    });
};

const overlaps = (layers: readonly (typeof Ink.Layer.Type)[]): boolean => {
    const regions = layers.map(Ink.regionOf);
    const union = Region.unionAll(regions).area();
    return Number.sumAll(regions.map((region) => region.area())) - union > Path.Tolerance.binary32(union);
};

const pictureLayers = (image: Extract<usvg.Node, { readonly kind: 'image' }>, { transform, clips, opacity }: Scope): readonly (typeof Ink.Layer.Type)[] =>
    Array.fromNullishOr(nodeExtent(image)).map(({ x, y, width, height }) => {
        const region = Region.of(Path.fromShape({ _tag: 'Rect', x, y, width, height }).transform(transform));
        return Ink.Layer.cases.Fill.make({ region: clipRegion(region, clips), paint: Ink.Paint.cases.Server.make({ kind: 'image' }), opacity });
    });

const pathLayers = (path: usvg.Path, scope: Scope): Layers => {
    using resources = new DisposableStack();
    const transform = transformOf(resources.use(path.absTransform())).compose(scope.transform);
    const local = Path.fromCommands(path.data().map(commandOf));
    const readPaint = ({ paint, opacity }: usvg.Fill | usvg.Stroke) => ({ paint: paint.type === 'color' ? scope.paintOf(paint.value) : Ink.Paint.cases.Server.make({ kind: resources.adopt(paint.type, () => paint.value.dispose()) }), opacity: opacity * scope.opacity });
    const surface = (region: Region, style: usvg.Fill | usvg.Stroke) => scope.surface.make({ region: clipRegion(region, scope.clips), ...readPaint(style) });
    const uniform = scope.surface === Ink.Layer.cases.Fill && scope.clips.length === 0 ? uniformScale(transform) : Option.none();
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
                return Option.match(uniform, { onSome: () => Ink.Layer.cases.Stroke.make({ path: local.transform(transform), stroke: pen, ...readPaint(style) }), onNone: () => surface(pen.outline(local).transform(transform), style) });
            },
        );
    return Option.fromNullOr(resources.use(path.stroke())).pipe(
        Result.transposeMapOption(strokeLayer),
        Result.map((stroke) => {
            const layers = { stroke, fill: Option.map(Option.fromNullOr(resources.use(path.fill())), (style) => surface(Region.of(local.transform(transform), FILL_RULES[style.rule]), style)) };
            return ORDER[path.paintOrder()].flatMap((role) => Option.toArray(layers[role]));
        }),
    );
};

// --- [CLIPS]

const clipsOf = (clip: usvg.ClipPath | null, owner: usvg.Group, scope: Scope): Result.Result<readonly Region[], IconographyError> => {
    using resources = new DisposableStack();
    return Option.match(Option.fromNullOr(clip), {
        onNone: () => Result.succeed([]),
        onSome: (clipPath) =>
            Result.gen(function* () {
                const transform = transformOf(resources.use(clipPath.transform()))
                    .compose(transformOf(resources.use(owner.absTransform())))
                    .compose(scope.transform);
                const layers = yield* groupLayers(resources.use(clipPath.root()), { ...scope, transform, opacity: 1, clips: [], surface: Ink.Layer.cases.Fill, isExact: false });
                return [Region.unionAll(layers.map(Ink.regionOf)), ...(yield* clipsOf(resources.use(clipPath.clipPath()), owner, scope))];
            }),
    });
};

const clipRegion = (region: Region, clips: readonly Region[]): Region => Array.match(clips, { onEmpty: () => region, onNonEmpty: (all) => region.combine(all, 'intersection') });

// --- [GEOMETRY]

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
