import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Transform } from '@rasm/vector/primitives/transform';
import { Region } from '@rasm/vector/region';
import { Array, Match, Number, Option, Predicate, Result, Schema, String, Struct } from 'effect';
import type { tiny_skia, usvg } from 'resvg-napi';
import { IconographyError } from '#/errors';
import { Ink } from '#/rendition/ink';
import { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

type Scope = {
    readonly chain: readonly Transform[];
    readonly opacity: number;
    readonly clips: readonly Region[];
    readonly surface: 'Fill' | 'Text';
    readonly paint: (paint: usvg.Paint) => typeof Ink.Paint.Type;
    readonly subject: string;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILL_RULES = { nonZero: 'nonzero', evenOdd: 'evenodd' } as const satisfies Record<usvg.FillRule, typeof Path.FillRule.Type>;
const ORDER = { fillAndStroke: ['fill', 'stroke'], strokeAndFill: ['stroke', 'fill'] } as const satisfies Record<usvg.PaintOrder, readonly ('fill' | 'stroke')[]>;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    decodeJoin({ _tag: String.capitalize(style.linejoin), limit: style.miterlimit }).pipe(
        Result.mapError(IconographyError.from({ _tag: 'Unsupported', format: 'svg', variant: style.linejoin }, subject)),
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
        return [
            Region.unionAll(
                drawn.map(
                    Match.type<typeof Ink.Layer.Type>().pipe(
                        Match.tag('Stroke', ({ path, stroke }) => stroke.outline(path)),
                        Match.orElse(({ region }) => region),
                    ),
                ),
            ),
            ...nested,
        ];
    });

const groupLayers = (group: usvg.Group, scope: Scope): Result.Result<readonly (typeof Ink.Layer.Type)[], IconographyError> =>
    Result.gen(function* () {
        yield* Result.liftPredicate(group.mask(), Predicate.isNull, () => IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: 'mask' }, scope.subject));
        yield* Result.liftPredicate(group.filters(), Array.isReadonlyArrayEmpty, () => IconographyError.of({ _tag: 'Unsupported', format: 'svg', variant: 'filter' }, scope.subject));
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
                                      const surface = (region: Region, paint: usvg.Paint, opacity: number): typeof Ink.Layer.Type =>
                                          Ink.Layer.cases[inner.surface].make({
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
                                                      strokeOf(style, Number.multiplyAll(matched.scale.value), inner.subject).pipe(Result.map((placed) => Option.some(Ink.Layer.cases.Stroke.make({ path: place(local), stroke: placed, paint: inner.paint(style.paint), opacity: style.opacity * inner.opacity })))),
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

const inkFromTree = (tree: usvg.Tree, master: Master, paint: Scope['paint']): Result.Result<Ink, IconographyError> =>
    Result.gen(function* () {
        const subject = Master.subject(master);
        using size = tree.size();
        using root = tree.root();
        const design = yield* Transform.viewport(master.viewBox, { width: size.width(), height: size.height() }, Option.getOrUndefined(master.preserveAspectRatio)).pipe(
            Option.flatMap((viewport) => viewport.inverse()),
            Result.fromOption(() => IconographyError.of({ _tag: 'Render' }, subject)),
        );
        return Ink.make({ canvas: master.viewBox, layers: yield* groupLayers(root, { chain: [design], opacity: 1, clips: [], surface: 'Fill', paint, subject }) });
    });

const decodeJoin = Schema.decodeUnknownResult(Path.Join);

// --- [EXPORTS] -------------------------------------------------------------------------

export { inkFromTree };
