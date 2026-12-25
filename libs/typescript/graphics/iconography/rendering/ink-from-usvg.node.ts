import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Transform } from '@rasm/vector/primitives/transform';
import { Region } from '@rasm/vector/region';
import { Array, Match, Number, Option, Result, Struct } from 'effect';
import type { tiny_skia, usvg } from 'resvg-napi';
import { IconographyError } from '#/errors';
import { Ink } from '#/rendering/ink';
import type { Master } from '#/source/master';

// --- [VALUES] --------------------------------------------------------------------------

const FILL_RULES = { nonZero: 'nonzero', evenOdd: 'evenodd' } as const satisfies Record<usvg.FillRule, typeof Path.FillRule.Type>;
const JOINS: Partial<Record<usvg.LineJoin, (stroke: { readonly limit: number }) => typeof Path.Join.Type>> = { miter: Path.Join.cases.Miter.make, round: () => Path.Join.cases.Round.make({}), bevel: () => Path.Join.cases.Bevel.make({}) };
const ORDER = { fillAndStroke: ['fill', 'stroke'], strokeAndFill: ['stroke', 'fill'] } as const satisfies Record<usvg.PaintOrder, readonly ('fill' | 'stroke')[]>;

// --- [TYPES] ---------------------------------------------------------------------------

type Layers = Result.Result<readonly (typeof Ink.Layer.Type)[], IconographyError>;
type Scope = { readonly chain: readonly Transform[]; readonly opacity: number; readonly clips: readonly Region[]; readonly surface: 'Fill' | 'Text'; readonly paint: (paint: usvg.Color | Exclude<usvg.Paint['type'], 'color'>) => typeof Ink.Paint.Type; readonly subject: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const inkFromUsvg = (tree: usvg.Tree, master: Master, paint: Scope['paint']): Result.Result<Ink, IconographyError> => {
    using size = tree.size();
    using root = tree.root();
    return Transform.viewport(master.viewBox, { width: size.width(), height: size.height() }, Option.getOrUndefined(master.preserveAspectRatio)).pipe(
        Option.flatMap((viewport) => viewport.inverse()),
        Result.fromOption(() => IconographyError.of({ _tag: 'Render' }, master.subject)),
        Result.flatMap((design) => groupLayers(root, { chain: [design], opacity: 1, clips: [], surface: 'Fill', paint, subject: master.subject })),
        Result.map((layers) => Ink.make({ canvas: master.viewBox, layers })),
    );
};

const groupLayers = (group: usvg.Group, scope: Scope): Layers => {
    using resources = new DisposableStack();
    const effects = [...Array.fromNullishOr(resources.use(group.mask())).map(() => 'mask'), ...group.filters().map((filter) => resources.adopt('filter', () => filter.dispose()))];
    return Result.gen(function* () {
        yield* Array.match(effects, { onEmpty: () => Result.void, onNonEmpty: ([variant]) => Result.fail(IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant }, scope.subject)) });
        const clips = yield* clipsOf(resources.use(group.clipPath()), group, scope);
        const inner = { ...scope, opacity: scope.opacity * group.opacity(), clips: [...scope.clips, ...clips] };
        const layers = group
            .children()
            .map((child) => resources.adopt(child, ({ value }) => value.dispose()))
            .map(
                Match.type<usvg.Node>().pipe(
                    Match.withReturnType<Layers>(),
                    Match.discriminatorsExhaustive('kind')({
                        group: ({ value }) => groupLayers(value, inner),
                        image: () => Result.succeed([]),
                        text: ({ value }) => groupLayers(resources.use(value.flattened()), { ...inner, surface: 'Text' }),
                        path: ({ value }) => (value.isVisible() ? pathLayers(value, inner) : Result.succeed([])),
                    }),
                ),
            );
        return Array.flatten(yield* Result.all(layers));
    });
};

const clipsOf = (clip: usvg.ClipPath | null, owner: usvg.Group, scope: Scope): Result.Result<readonly Region[], IconographyError> => {
    using resources = new DisposableStack();
    return Option.match(Option.fromNullOr(clip), {
        onNone: () => Result.succeed([]),
        onSome: (held) =>
            Result.gen(function* () {
                const chain = [transformOf(resources.use(held.transform())), transformOf(resources.use(owner.absTransform())), ...scope.chain];
                const layers = yield* groupLayers(resources.use(held.root()), { ...scope, chain, opacity: 1, clips: [], surface: 'Fill' });
                return [Region.unionAll(layers.map((layer) => Ink.regionOf(layer))), ...(yield* clipsOf(resources.use(held.clipPath()), owner, scope))];
            }),
    });
};

const pathLayers = (path: usvg.Path, scope: Scope): Layers => {
    using resources = new DisposableStack();
    const chain = [transformOf(resources.use(path.absTransform())), ...scope.chain];
    const local = Path.fromCommands(path.data().map(commandOf));
    const place = (geometry: Path) => geometry.map((point) => chain.reduce((placed, matrix) => matrix.apply(placed), point));
    const painted = ({ paint, opacity }: usvg.Fill | usvg.Stroke) => ({ paint: scope.paint(paint.type === 'color' ? paint.value : resources.adopt(paint.type, () => paint.value.dispose())), opacity: opacity * scope.opacity });
    const surface = (region: Region, style: usvg.Fill | usvg.Stroke) => Ink.Layer.cases[scope.surface].make({ region: Array.match(scope.clips, { onEmpty: () => region, onNonEmpty: (all) => region.combine(all, 'intersection') }), ...painted(style) });
    const uniform = scope.surface === 'Fill' && scope.clips.length === 0 ? Option.all(chain.map(uniformScale)).pipe(Option.map(Number.multiplyAll)) : Option.none();
    const stroked = (style: usvg.Stroke) =>
        Result.map(
            Result.fromNullishOr(JOINS[style.linejoin], () => IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: style.linejoin }, scope.subject)),
            (join) => {
                const factor = Option.getOrElse(uniform, () => 1);
                const pen = Stroke.make({
                    width: style.width * factor,
                    cap: style.linecap,
                    join: join({ limit: style.miterlimit }),
                    pattern: Option.fromNullOr(style.dasharray).pipe(Option.filter(Array.isArrayNonEmpty), Option.match({ onNone: () => Stroke.Dash.cases.Solid.make({}), onSome: (array) => Stroke.Dash.cases.Dashed.make({ array: Array.map(array, Number.multiply(factor)), offset: style.dashoffset * factor }) })),
                });
                return Option.match(uniform, {
                    onSome: () => Ink.Layer.cases.Stroke.make({ path: place(local), stroke: pen, ...painted(style) }),
                    onNone: () => {
                        const outline = pen.outline(local);
                        return surface(Region.of(place(outline.path), outline.fillRule), style);
                    },
                });
            },
        );
    return Option.fromNullOr(resources.use(path.stroke())).pipe(
        Result.transposeMapOption(stroked),
        Result.map((stroke) => {
            const layers = { stroke, fill: Option.map(Option.fromNullOr(resources.use(path.fill())), (style) => surface(Region.of(place(local), FILL_RULES[style.rule]), style)) };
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
