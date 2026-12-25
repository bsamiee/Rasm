import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Transform } from '@rasm/vector/primitives/transform';
import { Region } from '@rasm/vector/region';
import { Array, Match, Number, Option, pipe, Predicate, Result, Schema, String, Struct } from 'effect';
import type { tiny_skia, usvg } from 'resvg-napi';
import { IconographyError } from '#/errors';
import { Ink } from '#/rendition/ink';
import { Master } from '#/source/master';

// --- [VALUES] --------------------------------------------------------------------------

const FILL_RULES = { nonZero: 'nonzero', evenOdd: 'evenodd' } as const satisfies Record<usvg.FillRule, typeof Path.FillRule.Type>;
const ORDER = { fillAndStroke: ['fill', 'stroke'], strokeAndFill: ['stroke', 'fill'] } as const satisfies Record<usvg.PaintOrder, readonly ('fill' | 'stroke')[]>;

// --- [TYPES] ---------------------------------------------------------------------------

type Scope = { readonly chain: readonly Transform[]; readonly opacity: number; readonly clips: readonly Region[]; readonly surface: 'Fill' | 'Text'; readonly paint: (paint: usvg.Color | Exclude<usvg.Paint['type'], 'color'>) => typeof Ink.Paint.Type; readonly subject: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const transformOf = (matrix: tiny_skia.Transform): Transform => Transform.make(Struct.renameKeys(matrix.toObject(), { sx: 'a', ky: 'b', kx: 'c', sy: 'd', tx: 'e', ty: 'f' }));

const commandOf = Match.type<tiny_skia.PathSegment>().pipe(
    Match.discriminatorsExhaustive('type')({
        moveTo: ({ value }) => Path.Command.Move({ to: value }),
        lineTo: ({ value }) => Path.Command.Line({ to: value }),
        quadTo: ({ value: [control, to] }) => Path.Command.Quadratic({ control, to }),
        cubicTo: ({ value: [control1, control2, to] }) => Path.Command.Cubic({ control1, control2, to }),
        close: () => Path.Command.Close(),
    }),
);

const clipsOf = (clip: usvg.ClipPath, owner: usvg.Group, scope: Scope): Result.Result<readonly Region[], IconographyError> => {
    using resources = new DisposableStack();
    return Result.gen(function* () {
        const chain = [transformOf(resources.use(clip.transform())), transformOf(resources.use(owner.absTransform())), ...scope.chain];
        const layers = yield* Layers.group(resources.use(clip.root()), { ...scope, chain, opacity: 1, clips: [], surface: 'Fill' });
        const nested = yield* Result.transposeMapOption(Option.fromNullOr(resources.use(clip.clipPath())), (child) => clipsOf(child, owner, scope));
        return [Region.unionAll(layers.map((layer) => Ink.Layer.matchOrElse(layer, { Stroke: ({ path, stroke }) => stroke.outline(path) }, ({ region }) => region))), ...Option.getOrElse(nested, Array.empty)];
    });
};

const Layers = {
    path: (path: usvg.Path, scope: Scope): Result.Result<readonly (typeof Ink.Layer.Type)[], IconographyError> => {
        using resources = new DisposableStack();
        return Result.gen(function* () {
            const chain = [transformOf(resources.use(path.absTransform())), ...scope.chain];
            const local = Path.fromCommands(path.data().map(commandOf));
            const place = (geometry: Path) => geometry.map((point) => chain.reduce((placed, matrix) => matrix.apply(placed), point));
            const paintStyle = ({ paint, opacity }: usvg.Fill | usvg.Stroke) => ({ paint: scope.paint(paint.type === 'color' ? paint.value : resources.adopt(paint.type, () => paint.value.dispose())), opacity: opacity * scope.opacity });
            const surface = (region: Region, style: usvg.Fill | usvg.Stroke) => Ink.Layer.cases[scope.surface].make({ region: Array.match(scope.clips, { onEmpty: () => region, onNonEmpty: (all) => region.combine(all, 'intersection') }), ...paintStyle(style) });
            const drawn = yield* Result.transposeMapOption(Option.fromNullOr(resources.use(path.stroke())), (style) =>
                Result.gen(function* () {
                    const scale =
                        scope.surface === 'Fill' && scope.clips.length === 0
                            ? Option.all(chain.map((matrix) => Option.liftPredicate(matrix, ({ a, b, c, d }) => a * a + b * b === c * c + d * d && a * c + b * d === 0).pipe(Option.map(({ a, b }) => Math.hypot(a, b))))).pipe(Option.map(Number.multiplyAll))
                            : Option.none();
                    const { linejoin, miterlimit, linecap, width, dasharray, dashoffset } = style;
                    const join = yield* decodeJoin({ _tag: String.capitalize(linejoin), limit: miterlimit }).pipe(Result.mapError(IconographyError.from({ _tag: 'Unsupported', format: 'svg', variant: linejoin }, scope.subject)));
                    const factor = Option.getOrElse(scale, () => 1);
                    const pen = Stroke.make({
                        width: width * factor,
                        cap: linecap,
                        join,
                        pattern: Option.fromNullOr(dasharray).pipe(Option.filter(Array.isArrayNonEmpty), Option.match({ onNone: () => Stroke.Dash.cases.Solid.make({}), onSome: (array) => Stroke.Dash.cases.Dashed.make({ array: Array.map(array, Number.multiply(factor)), offset: dashoffset * factor }) })),
                    });
                    return Option.match(scale, {
                        onNone: () => {
                            const outline = pen.outline(local);
                            return surface(Region.of(place(outline.path), outline.fillRule), style);
                        },
                        onSome: () => Ink.Layer.cases.Stroke.make({ path: place(local), stroke: pen, ...paintStyle(style) }),
                    });
                }),
            );
            const layers = { fill: Option.map(Option.fromNullOr(resources.use(path.fill())), (style) => surface(Region.of(place(local), FILL_RULES[style.rule]), style)), stroke: drawn };
            return ORDER[path.paintOrder()].flatMap((role) => Option.toArray(layers[role]));
        });
    },
    group: (group: usvg.Group, scope: Scope): Result.Result<readonly (typeof Ink.Layer.Type)[], IconographyError> => {
        using resources = new DisposableStack();
        return Result.gen(function* () {
            yield* Result.liftPredicate(resources.use(group.mask()), Predicate.isNull, () => IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: 'mask' }, scope.subject));
            const filters = group.filters().map((filter) => resources.use(filter));
            yield* Result.liftPredicate(filters, Array.isReadonlyArrayEmpty, () => IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: 'filter' }, scope.subject));
            const clips = yield* Result.transposeMapOption(Option.fromNullOr(resources.use(group.clipPath())), (owner) => clipsOf(owner, group, scope));
            const inner = { ...scope, opacity: scope.opacity * group.opacity(), clips: [...scope.clips, ...Option.getOrElse(clips, Array.empty)] };
            return yield* pipe(
                group.children().map((child) => resources.adopt(child, ({ value }) => value.dispose())),
                Array.map(
                    Match.type<usvg.Node>().pipe(
                        Match.discriminatorsExhaustive('kind')({
                            group: ({ value }) => Layers.group(value, inner),
                            image: () => Result.succeed([]),
                            text: ({ value }) => Layers.group(resources.use(value.flattened()), { ...inner, surface: 'Text' }),
                            path: ({ value }) => (value.isVisible() ? Layers.path(value, inner) : Result.succeed([])),
                        }),
                    ),
                ),
                Result.all,
                Result.map(Array.flatten),
            );
        });
    },
};

const inkFromTree = (tree: usvg.Tree, master: Master, paint: Scope['paint']): Result.Result<Ink, IconographyError> => {
    using size = tree.size();
    using root = tree.root();
    const subject = Master.subject(master);
    return Result.gen(function* () {
        const design = yield* Transform.viewport(master.viewBox, { width: size.width(), height: size.height() }, Option.getOrUndefined(master.preserveAspectRatio)).pipe(
            Option.flatMap((viewport) => viewport.inverse()),
            Result.fromOption(() => IconographyError.of({ _tag: 'Render' }, subject)),
        );
        return Ink.make({ canvas: master.viewBox, layers: yield* Layers.group(root, { chain: [design], opacity: 1, clips: [], surface: 'Fill', paint, subject }) });
    });
};

const decodeJoin = Schema.decodeUnknownResult(Path.Join);

// --- [EXPORTS] -------------------------------------------------------------------------

export { inkFromTree };
