import { Array, Match, Number, Option, Order, Record, Result, Struct } from 'effect';
import { StyleTag } from 'harfbuzzjs/constants';
import type { Face } from '#/font/face';
import { Names } from '#/font/names';
import { CharacterStyle } from '#/style/character';

// --- [TYPES] ---------------------------------------------------------------------------

type Coordinates = Record.ReadonlyRecord<string, number>;
type Named = Face['stat']['values'][number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const registered = Record.map({ weight: StyleTag.WEIGHT, width: StyleTag.WIDTH, italic: StyleTag.ITALIC, slant: StyleTag.SLANT_ANGLE, size: StyleTag.OPTICAL_SIZE }, (tag) => String.fromCharCode(tag >>> 24, (tag >>> 16) & 0xff, (tag >>> 8) & 0xff, tag & 0xff));
const SIGNS = { clockwise: 1, counterclockwise: -1 } as const;
const SHEAR = CharacterStyle.fields.slope.schema.cases.Oblique.make({}).angle;
const OPTICAL_SIZING = {
    auto: (size: number): Coordinates => ({ [registered.size]: size }),
    none: (): Coordinates => ({}),
} as const satisfies Record<CharacterStyle['opticalSizing'], (size: number) => Coordinates>;
const PRECEDENCE = Order.Tuple([Order.Number, Order.flip(Order.Number), Order.Number]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolve = (face: Face, style: CharacterStyle): Coordinates => {
    const axes = Record.fromIterableWith(face.axes, (axis) => [axis.tag, axis]);
    const slope = CharacterStyle.fields.slope.schema.match(style.slope, {
        Normal: (): Coordinates => ({ [registered.italic]: 0, [registered.slant]: 0 }),
        Italic: ({ slant }): Coordinates =>
            Record.has(axes, registered.italic)
                ? { [registered.italic]: 1 }
                : {
                      [registered.slant]:
                          -slant.pipe(
                              Option.map((side) => SIGNS[side]),
                              Option.getOrElse(() => 1),
                          ) * SHEAR,
                  },
        Oblique: ({ angle }): Coordinates => (Record.has(axes, registered.slant) ? { [registered.slant]: -angle } : { [registered.italic]: angle > 0 ? 1 : 0 }),
    });
    return Record.filterMap({ [registered.weight]: style.weight, [registered.width]: style.width, ...slope, ...OPTICAL_SIZING[style.opticalSizing](style.size), ...style.variations }, (value, tag) =>
        Option.match(Record.get(axes, tag), { onNone: () => Result.failVoid, onSome: ({ min, max }) => Result.succeed(Number.clamp(value, { minimum: min, maximum: max })) }),
    );
};
const same = (left: number, right: number) => Names.spelled(left) === Names.spelled(right);
const name = (face: Face, coordinates: Coordinates): Option.Option<string> => {
    const at = (axis: string) =>
        Option.getOrElse(Record.get(coordinates, axis), () =>
            face.font.style(
                Iterator.from(axis)
                    .map((character) => character.codePointAt(0) ?? 0)
                    .reduce((code, point) => code * 0x1_00 + point, 0),
            ),
        );
    const [combined, single] = Array.partition(
        face.stat.values.filter((named) => !named.olderSibling && Record.every(named.values, (location, axis) => Match.valueTags(location, { Point: ({ value }) => same(value, at(axis)), Range: ({ min, max }) => Number.between(at(axis), { minimum: min, maximum: max }) || same(min, at(axis)) || same(max, at(axis)) }))),
        (named) => (Record.size(named.values) > 1 ? Result.succeed(named) : Result.fail(named)),
    );
    const [covered, chosen] = Array.mapAccum(
        Array.sortWith(combined, (named) => Record.size(named.values), Order.flip(Order.Number)),
        new Set<string>(),
        (taken, named) => {
            const axes = new Set(Record.keys(named.values));
            return taken.isDisjointFrom(axes) ? ([taken.union(axes), Option.some(named)] as const) : ([taken, Option.none<Named>()] as const);
        },
    );
    const candidates = Array.groupBy(
        single.flatMap((named) => Record.toEntries(named.values).map(([axis, location]) => ({ axis, location, named }))),
        Struct.get('axis'),
    );
    const selected = [
        ...Array.getSomes(chosen),
        ...Record.collect(
            Record.filter(candidates, (_, axis) => !covered.has(axis)),
            (axis, held) =>
                Array.min(
                    held,
                    Order.mapInput(PRECEDENCE, ({ location }: { readonly location: Named['values'][string] }) =>
                        Match.valueTags(location, {
                            Point: () => [1, 0, 0] as const,
                            Range: ({ nominal, min, max }) => [same(nominal, at(axis)) ? 0 : 2, max, min] as const,
                        }),
                    ),
                ).named,
        ),
    ];
    const labels = Array.sortWith(
        selected.filter((named) => !named.elidable),
        Struct.get('ordering'),
        Order.Number,
    ).map(Struct.get('name'));
    return Array.findFirst(face.namedInstances, (instance) => face.axes.every(({ tag }) => Option.exists(Record.get(instance.variations, tag), (stated) => same(stated, at(tag))))).pipe(
        Option.flatMap(Struct.get('style')),
        Option.orElse(() =>
            Array.match(selected, {
                onEmpty: Option.none,
                onNonEmpty: (picked) =>
                    Array.match(labels, {
                        onEmpty: () =>
                            Option.orElse(face.stat.fallback, () =>
                                Option.map(
                                    Array.findFirst(picked, (named) => Record.has(named.values, registered.weight)),
                                    Struct.get('name'),
                                ),
                            ),
                        onNonEmpty: (named) => Option.some(named.join(' ')),
                    }),
            }),
        ),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Variations = {
    registered,
    resolve,
    font: (face: Face, style: CharacterStyle, synthesis: typeof Face.Synthesis.Type) => {
        const font = face.instance(resolve(face, style), synthesis);
        return { font, em: (units: number) => face.em(units), metrics: face.metrics.at(font) };
    },
    name,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Variations };
