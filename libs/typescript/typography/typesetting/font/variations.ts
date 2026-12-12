import { Array, Equivalence, Function, Match, Number, Option, Order, Record, Result, Struct } from 'effect';
import { StyleTag, tagFromString, tagToString } from 'harfbuzzjs/constants';
import type { Face } from '#/font/face';
import { CharacterStyle } from '#/style/character';

// --- [TYPES] ---------------------------------------------------------------------------

type Coordinates = Record.ReadonlyRecord<string, number>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const registered = Record.map({ weight: StyleTag.WEIGHT, width: StyleTag.WIDTH, italic: StyleTag.ITALIC, slant: StyleTag.SLANT_ANGLE, size: StyleTag.OPTICAL_SIZE }, tagToString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const same = Equivalence.mapInput(Equivalence.Number, (value: number) => Math.round(value * 0x1_00_00));
const resolve = (face: Face, style: CharacterStyle): Coordinates => {
    const axes = Record.fromIterableWith(face.axes, (axis) => [axis.tag, axis]);
    const slope = CharacterStyle.fields.slope.schema.match(style.slope, {
        Normal: (): Coordinates => ({ [registered.italic]: 0, [registered.slant]: 0 }),
        Italic: (): Coordinates => (Record.has(axes, registered.italic) ? { [registered.italic]: 1 } : { [registered.slant]: -style.angle() }),
        Oblique: ({ angle }): Coordinates => (Record.has(axes, registered.slant) ? { [registered.italic]: 0, [registered.slant]: -angle } : { [registered.italic]: angle > 0 ? 1 : 0 }),
    });
    return Record.filterMap({ [registered.weight]: style.weight, [registered.width]: style.width, ...slope, ...{ auto: { [registered.size]: style.size }, none: {} }[style.opticalSizing], ...style.variations }, (value, tag) =>
        Record.get(axes, tag).pipe(
            Option.map(({ min, max }) => Number.clamp(value, { minimum: min, maximum: max })),
            Result.fromOption(Function.constVoid),
        ),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Variations = {
    registered,
    resolve,
    font: (face: Face, style: CharacterStyle, synthesis: typeof Face.Synthesis.Type) => {
        const font = face.instance(resolve(face, style), synthesis);
        return { font, unitsPerEm: face.unitsPerEm, em: (units: number) => face.em(units), metrics: face.metrics.at(font), layout: face.layout };
    },
    name: (face: Face, coordinates: Coordinates): Option.Option<string> => {
        const at = (axis: string) => Option.getOrElse(Record.get(coordinates, axis), () => face.font.style(tagFromString(axis)));
        const stated = face.stat.values.filter((named) => !named.olderSibling).map((named) => ({ named, spans: Record.map(named.values, (location) => Match.valueTags(location, { Point: ({ value }) => ({ min: value, nominal: value, max: value }), Range: (range) => range })) }));
        const [combined, single] = Array.partition(
            stated.filter(({ spans }) => Record.every(spans, ({ min, max }, axis) => Number.between(at(axis), { minimum: min, maximum: max }) || same(min, at(axis)) || same(max, at(axis)))),
            (entry) => (Record.size(entry.spans) > 1 ? Result.succeed(entry) : Result.fail(entry)),
        );
        const [covered, chosen] = Array.mapAccum(
            Array.sortWith(combined, ({ spans }) => Record.size(spans), Order.flip(Order.Number)),
            new Set<string>(),
            (taken, { named, spans }) => {
                const axes = new Set(Record.keys(spans));
                const free = taken.isDisjointFrom(axes);
                return [free ? taken.union(axes) : taken, free ? Option.some(named) : Option.none()] as const;
            },
        );
        const candidates = Array.groupBy(
            single.flatMap(({ named, spans }) => Record.toEntries(spans).map(([axis, span]) => ({ axis, span, named }))),
            Struct.get('axis'),
        );
        const selected = [
            ...Array.getSomes(chosen),
            ...Record.collect(
                Record.filter(candidates, (_, axis) => !covered.has(axis)),
                (axis, held) =>
                    Array.min(
                        held,
                        Order.mapInput(
                            Order.Tuple([Order.Boolean, Order.Boolean, Order.flip(Order.Number)]),
                            ({ span }) => [span.min < span.max && held.some((other) => other.span.min <= span.min && span.max <= other.span.max && other.span.max - other.span.min > span.max - span.min), !same(span.nominal, at(axis)), span.max] as const,
                        ),
                    ).named,
            ),
        ];
        const labels = Array.sortWith(
            selected.filter((named) => !named.elidable),
            Struct.get('ordering'),
            Order.Number,
        ).map(Struct.get('name'));
        return Array.findFirst(face.namedInstances, (instance) => face.axes.every(({ tag }) => Option.exists(Record.get(instance.variations, tag), (value) => same(value, at(tag))))).pipe(
            Option.flatMap(Struct.get('style')),
            Option.orElse(() =>
                Array.isArrayNonEmpty(stated) && stated.every(({ spans }) => Record.keys(spans).every((axis) => covered.has(axis) || Record.has(candidates, axis)))
                    ? Array.match(labels, {
                          onEmpty: () =>
                              Option.orElse(face.stat.fallback, () =>
                                  Option.map(
                                      Array.findFirst(selected, (named) => Record.has(named.values, registered.weight)),
                                      Struct.get('name'),
                                  ),
                              ),
                          onNonEmpty: (named) => Option.some(named.join(' ')),
                      })
                    : Option.none(),
            ),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Variations };
