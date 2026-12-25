import { Array, Effect, Number, Option, pipe, Record, Schema, SchemaIssue, SchemaTransformation, String } from 'effect';
import { Path } from '#/path';
import { Point } from '#/primitives/point';
import { Transform } from '#/primitives/transform';
import type { Region } from '#/region';

// --- [VALUES] --------------------------------------------------------------------------

const LINE_BREAK = /\r\n|[\n\r]/v;

const LEADING_ZERO = /^(?<sign>-?)0(?=\.)/v;

const NAME = /^(?!.*,)\S(?:.*\S)?$/v;

const TEXT = /^\S(?:.*\S)?$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Family = Schema.Struct({
    angle: Schema.Finite,
    origin: Point,
    offset: Point.check(Schema.makeFilter(({ y }) => y !== 0 || 'perpendicular spacing other than zero, as zero stacks every line on the first')),
    dashes: Schema.Array(Schema.Finite).check(Schema.makeFilter((dashes) => dashes.length === 0 || dashes.some((dash) => dash !== 0) || 'dash pattern of positive length, as zero length repeats without end')),
});

const Numeral = Schema.NonEmptyString.pipe(Schema.decodeTo(Schema.Finite, SchemaTransformation.transform({ decode: Number.Number, encode: (value) => `${value}`.replace(LEADING_ZERO, '$<sign>') })));

const Line = Schema.String.pipe(
    Schema.decodeTo(
        Schema.Array(Schema.String),
        SchemaTransformation.transform({ decode: (line): readonly string[] => String.split(line, ',').map(String.trim), encode: (fields) => [fields.slice(0, 1), fields.slice(1, 3), fields.slice(3, 5), fields.slice(5)].flatMap((group) => (group.length === 0 ? [] : [group.join(',')])).join(', ') }),
    ),
    Schema.decodeTo(Schema.TupleWithRest(Schema.Tuple([Numeral.pipe(Schema.decodeTo(Path.Angle)), Numeral, Numeral, Numeral, Numeral]), [Numeral]), SchemaTransformation.passthroughSupertype()),
    Schema.decodeTo(
        Family,
        SchemaTransformation.transform({
            decode: ([angle, x, y, shift, spacing, ...dashes]): typeof Family.Encoded => ({ angle, origin: { x, y }, offset: { x: shift, y: spacing }, dashes }),
            encode: ({ angle, origin, offset, dashes }): readonly [number, number, number, number, number, ...number[]] => [angle, origin.x, origin.y, offset.x, offset.y, ...dashes],
        }),
    ),
);

const Pattern = Schema.Struct({ families: Schema.Array(Line), description: Schema.optionalKey(Schema.String.check(Schema.isPattern(TEXT))) });

class Hatch extends Schema.Class<Hatch, { readonly brand: unique symbol }>('Hatch')({ families: Schema.NonEmptyArray(Family), description: Schema.optionalKey(Schema.String) }) {
    static readonly Family = Family;
    static readonly Pat = Schema.String.pipe(
        Schema.decodeTo(
            Schema.Record(Schema.String.check(Schema.isPattern(NAME)), Pattern.pipe(Schema.decodeTo(Hatch, SchemaTransformation.passthroughSupertype()))),
            SchemaTransformation.transformEffect({
                decode: (text, options): Effect.Effect<Record<string, typeof Pattern.Encoded>, SchemaIssue.Issue> => {
                    const [orphans, patternLines] = Array.span(
                        text
                            .split(LINE_BREAK)
                            .values()
                            .map(String.trim)
                            .filter((line) => line !== '' && !line.startsWith(';')),
                        (line) => !line.startsWith('*'),
                    );
                    return Array.match(orphans, {
                        onEmpty: () =>
                            pipe(
                                Array.chop(patternLines, ([header, ...lines]) => {
                                    const [name, ...rest] = String.split(header.slice(1), ',');
                                    const [families, next] = Array.span(lines, (line) => !line.startsWith('*'));
                                    const description = String.trim(rest.join(','));
                                    return [[String.trim(name), { families, ...(String.isNonEmpty(description) && { description }) }] as const, next];
                                }),
                                Array.dedupeWith((a, b) => a[0] === b[0]),
                                Record.fromEntries,
                                Effect.succeed,
                            ),
                        onNonEmpty: ([orphan]) => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'PAT *NAME header before family lines' }, orphan, options)),
                    });
                },
                encode: (patterns) =>
                    Effect.succeed(
                        Record.collect(patterns, (name, { families, description }) => [description === undefined ? `*${name}` : `*${name}, ${description}`, ...families])
                            .flat()
                            .map((line) => `${line}\n`)
                            .join(''),
                    ),
            }),
        ),
    );

    fill(region: Region): Path {
        return Path.concat(
            ...this.families.map((family) => {
                const level = region.transform(Transform.translate(Point.scale(family.origin, -1)).compose(Transform.rotate(-family.angle)));
                return drawFamily(level, family).transform(Transform.rotate(family.angle).compose(Transform.translate(family.origin)));
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeRange = <A>(low: number, high: number, make: (index: number) => A): readonly A[] => globalThis.Array.from({ length: Math.floor(high) - Math.ceil(low) + 1 }, (_, step) => make(Math.ceil(low) + step));

const drawFamily = (region: Region, { offset, dashes }: typeof Family.Type): Path =>
    Option.match(region.bounds(), {
        onNone: () => Path.empty,
        onSome: ({ minX, minY, maxX, maxY, magnitude }) => {
            const lines = makeRange(Math.min(minY / offset.y, maxY / offset.y), Math.max(minY / offset.y, maxY / offset.y), (index) => [Point.of(minX, index * offset.y), Point.of(maxX, index * offset.y)]);
            const chords = Array.chunksOf(lines, Math.sqrt(lines.length)).flatMap((group) => region.clip(Path.fromPolygons(group, { closed: false })).toPolygons());
            const [period, pattern] = Array.mapAccum(dashes, 0, (lead, dash) => [lead + Math.abs(dash), { lead, dash }]);
            const dashesOn = ([from = Point.zero, to = from]: readonly Point[]) => {
                const phase = (from.y * offset.x) / offset.y;
                return makeRange(Math.floor((from.x - phase) / period), (to.x - phase) / period, (repeat) => phase + repeat * period)
                    .flatMap((start) => pattern.map(({ lead, dash }) => ({ dash, low: Math.max(start + lead, from.x), high: Math.min(start + lead + dash, to.x) })))
                    .filter(({ dash, low, high }) => (dash === 0 ? high >= low : high - low > Path.Tolerance.binary32(magnitude)))
                    .map(({ low, high }) => [Point.of(low, from.y), Point.of(high, from.y)]);
            };
            return Path.fromPolygons(dashes.length === 0 ? chords : chords.flatMap(dashesOn), { closed: false });
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hatch };
