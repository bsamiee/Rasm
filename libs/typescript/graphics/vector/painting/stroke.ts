import { Array, Effect, Function, Number, Schema, SchemaIssue, SchemaParser, SchemaTransformation, String, Struct } from 'effect';
import { outline, type ProfilePath } from 'paper/offset';
import { Path } from '#/path';
import { Box } from '#/primitives/box';
import { Length } from '#/primitives/length';
import { PathMeasure } from '#/queries/path-measure';
import { Region } from '#/region';

// --- [VALUES] --------------------------------------------------------------------------

const MITER_LIMIT = 4;

// --- [TYPES] ---------------------------------------------------------------------------

const Dash = Schema.TaggedUnion({
    Solid: {},
    Dashed: {
        array: Schema.NonEmptyArray(Box.Extent).check(Schema.makeFilter((array) => Number.sumAll(array) > 0 || 'dash array summing to zero draws a solid stroke')),
        offset: Schema.Finite,
        alignment: Schema.Literals(['exact', 'corners']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('exact')), Schema.withConstructorDefault(Effect.succeed('exact' as const))),
    },
});

const Profile = Schema.TaggedUnion({
    Uniform: {},
    Variable: { stops: Schema.NonEmptyArray(Schema.Struct({ at: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), width: Schema.optionalKey(Box.Extent), aspect: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))), angle: Schema.optionalKey(Schema.Finite), smooth: Schema.Boolean })) },
});

const UserLength = Length.Css.pipe(
    Schema.decodeTo(
        Schema.Finite,
        SchemaTransformation.transformEffect({
            decode: (length, options) => Length.match(length, { Absolute: (absolute) => Effect.succeed(Length.to(absolute, 'px')), Percentage: () => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'absolute CSS length, as a stroke percentage reads the viewport diagonal' }, length, options)) }),
            encode: (value) => Effect.succeed(Length.cases.Absolute.make({ value, unit: 'px' })),
        }),
    ),
);

const DashArray = Schema.String.pipe(
    Schema.decodeTo(
        Schema.Array(UserLength),
        SchemaTransformation.transform({
            decode: (text): readonly string[] => {
                const list = String.trim(text);
                return list === 'none' ? [] : list.split(/[\t\n\f\r ]+(?:,[\t\n\f\r ]*)?|,[\t\n\f\r ]*/v);
            },
            encode: (lengths) => (Array.isReadonlyArrayNonEmpty(lengths) ? lengths.join(',') : 'none'),
        }),
    ),
);

const Attributes = Schema.Struct({
    'stroke-width': Schema.optionalKey(UserLength),
    'stroke-linecap': Schema.optionalKey(Path.Cap),
    'stroke-linejoin': Schema.optionalKey(Schema.Literals(Struct.keys(Path.Join.cases).map((tag) => String.toLowerCase(tag)))),
    'stroke-miterlimit': Schema.optionalKey(Schema.FiniteFromString.pipe(Schema.decodeTo(Path.Join.cases.Miter.fields.limit))),
    'stroke-dasharray': Schema.optionalKey(DashArray),
    'stroke-dashoffset': Schema.optionalKey(UserLength),
});

class Stroke extends Schema.Class<Stroke, { readonly brand: unique symbol }>('Stroke')({
    width: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    cap: Path.Cap.pipe(Schema.withConstructorDefault(Effect.succeed('butt' as const))),
    join: Path.Join.pipe(Schema.withConstructorDefault(Effect.succeed(Path.Join.cases.Miter.make({ limit: MITER_LIMIT })))),
    pattern: Dash.pipe(Schema.withConstructorDefault(Effect.succeed(Dash.cases.Solid.make({})))),
    profile: Profile.pipe(Schema.withConstructorDefault(Effect.succeed(Profile.cases.Uniform.make({})))),
}) {
    static readonly Dash = Dash;
    static readonly Profile = Profile;
    static readonly Attributes = Attributes.pipe(
        Schema.decodeTo(
            Schema.toType(Stroke),
            SchemaTransformation.transformEffect({
                decode: ({ 'stroke-linejoin': keyword = 'miter', 'stroke-miterlimit': limit = MITER_LIMIT, 'stroke-dasharray': array = [], 'stroke-dashoffset': offset = 0, ...rest }, options) =>
                    SchemaParser.decodeEffect(Path.Join)({ _tag: String.capitalize(keyword), limit }, options).pipe(
                        Effect.flatMap((join) => Stroke.makeEffect({ ...Struct.renameKeys(rest, { 'stroke-width': 'width', 'stroke-linecap': 'cap' }), join, pattern: Array.isReadonlyArrayNonEmpty(array) && Number.sumAll(array) > 0 ? { _tag: 'Dashed', array, offset } : { _tag: 'Solid' } })),
                    ),
                encode: (stroke, options) =>
                    Profile.match(stroke.profile, {
                        Uniform: () =>
                            Effect.succeed({
                                'stroke-width': stroke.width,
                                'stroke-linecap': stroke.cap,
                                ...Struct.renameKeys(Path.Join.options(stroke.join), { join: 'stroke-linejoin', miterLimit: 'stroke-miterlimit' }),
                                ...Dash.match(stroke.pattern, { Solid: () => ({ 'stroke-dasharray': [] }), Dashed: ({ array, offset }) => ({ 'stroke-dasharray': array, 'stroke-dashoffset': offset }) }),
                            }),
                        Variable: () => Effect.fail(new SchemaIssue.Forbidden({ message: 'SVG stroke attributes hold no variable width' }, stroke, options)),
                    }),
            }),
        ),
    );

    dash(path: Path): Path {
        return Dash.match(this.pattern, {
            Solid: () => path,
            Dashed: ({ array, offset, alignment }) => {
                const [period, dashes] = Array.mapAccum(Array.chunksOf(array.length % 2 === 0 ? array : [...array, ...array], 2), 0, (lead, [on, off = 0]) => [lead + on + off, { lead, on }]);
                return Path.concat(...PathMeasure.of(path).contours.flatMap((contour) => ALIGNED[alignment](contour, { period, dashes, offset }).flatMap(([from, to]) => (to > from ? [contour.slice(from, to)] : []))));
            },
        });
    }
    outline(path: Path): Region {
        return outlines(this)(path);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ALIGNED = {
    exact: ({ length }, { period, dashes, offset }) =>
        Array.cartesianWith(Array.range(Math.floor(offset / period) - 1, Math.ceil((offset + length) / period)), dashes, (repeat, { lead, on }) => {
            const from = repeat * period + lead - offset;
            return [Math.max(from, 0), Math.min(from + on, length)];
        }),
    corners: ({ corners, closed, length }, { period, dashes }) => {
        const [first = 0] = corners;
        const half = Array.headNonEmpty(dashes).on / 2;
        const runs = Array.window(closed ? [...(corners.length === 0 ? [0] : corners), first + length] : [0, ...corners, length, length], 2).map(([from, to]) => {
            const repeats = Math.max(1, Math.round((to - from) / period));
            return { from, repeats, scale: (to - from) / (repeats * period) };
        });
        return runs.flatMap(({ from, repeats, scale }, run) => {
            const before = (run > 0 || closed ? runs.at(run - 1)?.scale : undefined) ?? 0;
            const [, ...inner] = Array.cartesianWith(Array.makeBy(repeats, Function.identity), dashes, (repeat, { lead, on }) => [from + scale * (repeat * period + lead - half), from + scale * (repeat * period + lead + on - half)] as const);
            return [[from - half * before, from + half * scale] as const, ...inner];
        });
    },
} as const satisfies Record<
    (typeof Dash.cases.Dashed.Type)['alignment'],
    (contour: PathMeasure['contours'][number], pattern: { readonly period: number; readonly dashes: Array.NonEmptyReadonlyArray<{ readonly lead: number; readonly on: number }>; readonly offset: number }) => readonly (readonly [from: number, to: number])[]
>;

const encodeAngle = Schema.encodeSync(Path.Angle);

const outlines = Function.memoize((stroke: Stroke) =>
    Function.memoize((path: Path): Region => {
        const stroked = outline(
            Profile.match(stroke.profile, {
                Uniform: () => path.toHandles(),
                Variable: ({ stops }) => Array.zipWith(path.toHandles(), PathMeasure.of(path).contours, (contour, { length }): ProfilePath => ({ ...contour, profile: stops.map(({ at, angle, ...pen }) => ({ ...pen, offset: at * length, ...(angle !== undefined && { angle: encodeAngle(angle) }) })) })),
            }),
            { width: stroke.width, cap: stroke.cap, ...Path.Join.options(stroke.join), ...Dash.match(stroke.pattern, { Solid: () => ({}), Dashed: ({ array, offset, alignment }) => ({ dashArray: [...array], dashOffset: offset, dashAlignment: alignment }) }) },
        );
        return Region.of(Path.fromHandles(stroked.paths), stroked.fillRule);
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stroke };
