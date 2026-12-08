import { Array, Effect, Match, Number, Option, pipe, Record, Schema, SchemaIssue, SchemaTransformation, String } from 'effect';
import { Numerical } from 'paper/core';
import { Path } from '#/path';
import { Point } from '#/point';
import type { Region } from '#/region';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEGREE = Math.PI / 180;

const ROUND_TRIP_DIGITS = Math.ceil(1 + Math.log10(2 / Number.Number.EPSILON));

const LINE_BREAK = /\r\n|[\n\r]/u;

const LEADING_ZERO = /^(?<sign>-?)0(?=\.)/u;

const NAME = /^(?!.*,)\S(?:.*\S)?$/u;

const TEXT = /^\S(?:.*\S)?$/u;

// --- [MODELS] --------------------------------------------------------------------------

class Family extends Schema.Opaque<Family>()(
    Schema.Struct({
        angle: Schema.Finite,
        origin: Point,
        offset: Point.check(Schema.makeFilter(({ y }) => y !== 0 || 'perpendicular spacing other than zero, as zero stacks every line on the first')),
        dashes: Schema.Array(Schema.Finite).check(Schema.makeFilter((dashes) => dashes.length === 0 || dashes.some((dash) => dash !== 0) || 'dash pattern of positive length, as zero length repeats without end')),
    }),
) {}

const Numeral = Schema.NonEmptyString.pipe(Schema.decodeTo(Schema.Finite, SchemaTransformation.transform({ decode: Number.Number, encode: (value) => `${value}`.replace(LEADING_ZERO, '$<sign>') })));

const Angle = Numeral.pipe(
    Schema.decodeTo(
        Schema.Finite,
        SchemaTransformation.transform({
            decode: (degrees) => degrees * DEGREE,
            encode: (radians) =>
                Array.range(1, ROUND_TRIP_DIGITS)
                    .map((digits) => Number.Number((radians / DEGREE).toPrecision(digits)))
                    .find((degrees) => degrees * DEGREE === radians) ?? radians / DEGREE,
        }),
    ),
);

const Line = Schema.String.pipe(
    Schema.decodeTo(
        Schema.Array(Schema.String),
        SchemaTransformation.transform({
            decode: (line): readonly string[] => String.split(line, ',').map(String.trim),
            encode: (fields) =>
                [fields.slice(0, 1), fields.slice(1, 3), fields.slice(3, 5), fields.slice(5)]
                    .filter(Array.isReadonlyArrayNonEmpty)
                    .map((group) => group.join(','))
                    .join(', '),
        }),
    ),
    Schema.decodeTo(Schema.TupleWithRest(Schema.Tuple([Angle, Numeral, Numeral, Numeral, Numeral]), [Numeral]), SchemaTransformation.passthroughSupertype()),
    Schema.decodeTo(
        Family,
        SchemaTransformation.transform({
            decode: ([angle, x, y, along, across, ...dashes]): typeof Family.Encoded => ({ angle, origin: { x, y }, offset: { x: along, y: across }, dashes }),
            encode: ({ angle, origin, offset, dashes }): readonly [number, number, number, number, number, ...number[]] => [angle, origin.x, origin.y, offset.x, offset.y, ...dashes],
        }),
    ),
);

const Pattern = Schema.Struct({ families: Schema.Array(Line), description: Schema.optionalKey(Schema.String.check(Schema.isPattern(TEXT))) });

class Hatch extends Schema.Class<Hatch, { readonly brand: unique symbol }>('Hatch')({
    families: Schema.NonEmptyArray(Family),
    description: Schema.optionalKey(Schema.String),
}) {
    // --- [SCHEMAS]

    static readonly Family = Family;
    static readonly Pat = Schema.String.pipe(
        Schema.decodeTo(
            Schema.Record(Schema.String.check(Schema.isPattern(NAME)), Pattern.pipe(Schema.decodeTo(Hatch, SchemaTransformation.passthroughSupertype()))),
            SchemaTransformation.transformEffect({
                decode: (text, options): Effect.Effect<Record<string, typeof Pattern.Encoded>, SchemaIssue.Issue> => {
                    const [orphans, headed] = Array.span(
                        text
                            .split(LINE_BREAK)
                            .map(String.trim)
                            .filter((line) => line !== '' && !line.startsWith(';')),
                        (line) => !line.startsWith('*'),
                    );
                    return Array.match(orphans, {
                        onEmpty: () =>
                            pipe(
                                Array.chop(headed, ([header, ...lines]) => {
                                    const [name, ...rest] = String.split(header.slice(1), ',');
                                    const [families, next] = Array.span(lines, (line) => !line.startsWith('*'));
                                    const description = String.trim(rest.join(','));
                                    return [[String.trim(name), { families, ...(description === '' ? {} : { description }) }] as const, next];
                                }),
                                Array.dedupeWith((a, b) => a[0] === b[0]),
                                Record.fromEntries,
                                Effect.succeed,
                            ),
                        onNonEmpty: ([orphan]) => Effect.fail(new SchemaIssue.InvalidValue({ message: 'family line before any *NAME header' }, orphan, options)),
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

    // --- [OPERATIONS]

    fill(region: Region): Path {
        return Option.match(region.bounds(), {
            onNone: () => Path.empty,
            onSome: (box) =>
                Path.concat(
                    ...this.families.map(({ angle, origin, offset, dashes }) => {
                        const along = Point.polar(angle, 1);
                        const across = Point.polar(angle + Math.PI / 2, 1);
                        const reach = (axis: Point) => {
                            const middle = Point.dot(Point.subtract(box.center, origin), axis);
                            const half = (Math.abs(axis.x) * box.width + Math.abs(axis.y) * box.height) / 2;
                            return { low: middle - half, high: middle + half };
                        };
                        const extent = reach(along);
                        const spread = reach(across);
                        const steps: readonly [number, number] = [spread.low / offset.y, spread.high / offset.y];
                        const [first, last] = [Math.ceil(Array.min(steps, Number.Order)), Math.floor(Array.max(steps, Number.Order))];
                        const chords = region.clip(
                            Path.fromPolygons(
                                last < first
                                    ? []
                                    : Array.range(first, last).map((index) => {
                                          const base = Point.add(origin, Point.scale(across, index * offset.y));
                                          return [Point.add(base, Point.scale(along, extent.low)), Point.add(base, Point.scale(along, extent.high))];
                                      }),
                                false,
                            ),
                        );
                        const phase = Point.subtract(along, Point.scale(across, offset.x / offset.y));
                        const position = (point: Point) => Point.dot(Point.subtract(point, origin), phase);
                        return Array.match(dashes, {
                            onEmpty: () => chords,
                            onNonEmpty: (pattern) => {
                                const [period, entries] = Array.mapAccum(pattern, 0, (lead, dash) => [lead + Math.abs(dash), { lead, dash }]);
                                const spans = chords.contours.flatMap(({ start, segments }) => Option.toArray(Array.last(segments)).map(({ to }) => ({ start, from: position(start), until: position(to) })));
                                const draws = spans.flatMap((span) => Array.cartesianWith(Array.range(Math.ceil(span.from / period - 1), Math.floor(span.until / period)), entries, (repeat, { lead, dash }) => ({ ...span, begin: repeat * period + lead, dash })));
                                return Path.fromPolygons(
                                    draws.flatMap(({ start, from, until, begin, dash }) => {
                                        const at = (distance: number) => Point.add(start, Point.scale(along, distance - from));
                                        return Match.value(dash).pipe(
                                            Match.when(0, () => (Number.between(begin, { minimum: from - Numerical.GEOMETRIC_EPSILON, maximum: until + Numerical.GEOMETRIC_EPSILON }) ? [[at(begin), at(begin)]] : [])),
                                            Match.when(Number.isGreaterThan(0), () => {
                                                const [low, high] = [Math.max(begin, from), Math.min(begin + dash, until)];
                                                return high - low > Numerical.GEOMETRIC_EPSILON ? [[at(low), at(high)]] : [];
                                            }),
                                            Match.orElse(() => []),
                                        );
                                    }),
                                    false,
                                );
                            },
                        });
                    }),
                ),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hatch };
