import { Color } from '@rasm/color/color';
import { type Algorithms, contrastAPCA, contrastDeltaPhi, contrastLstar, contrastMichelson, contrastWCAG21, contrastWeber, defaults } from 'colorjs.io/fn';
import { toPrecision } from 'colorjs.io/src/util.js';
import { Array, Effect, Number, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';
import { type AtrulePlain, type CssNodePlain, fromPlainObject, generate, lexer } from '#css-tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Serialize = (value: Color | number) => Option.Option<string>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPACITIES = ['opacity', 'fillOpacity', 'strokeOpacity'] as const;
const PAINTS = { fill: ['opacity', 'fillOpacity'], stroke: ['opacity', 'strokeOpacity'], color: ['opacity'], stopColor: [], floodColor: [], lightingColor: [] } as const satisfies Record<string, readonly (typeof OPACITIES)[number][]>;
const CONTRASTS = { WCAG21: contrastWCAG21, APCA: contrastAPCA, Michelson: contrastMichelson, Weber: contrastWeber, Lstar: contrastLstar, DeltaPhi: contrastDeltaPhi } as const satisfies Record<Algorithms, unknown>;
const PROPERTIES = Schema.decodeUnknownOption(Schema.Struct({ properties: Schema.Record(Schema.String, Schema.Unknown) }))(lexer).pipe(Option.map(({ properties }) => Record.fromIterableWith(Record.keys(properties), (name) => [String.camelCase(name), name])));

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const PartName = Schema.String.check(Schema.isPattern(/^-?[_a-zA-Z][_a-zA-Z0-9-]*$/u));
class Part extends Schema.Opaque<Part>()(
    Schema.Struct({
        ...Struct.Record(Struct.keys(PAINTS), Schema.optionalKey(Color.FromInput)),
        ...Struct.Record(OPACITIES, Schema.optionalKey(Unit)),
    }).check(Schema.isMinProperties(1)),
) {}
class Schemes extends Schema.Opaque<Schemes>()(
    Schema.Struct(
        Struct.Record(
            ['light', 'dark'],
            Schema.suspend((): typeof Theme => Theme),
        ),
    ),
) {}
const Finding = Schema.TaggedUnion({
    Contrast: {
        part: Schema.Option(PartName),
        property: Schema.Literals(Struct.keys(PAINTS)),
        backdrop: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
        algorithm: Schema.Literals(Struct.keys(CONTRASTS)),
        contrast: Schema.Finite,
        minimum: Schema.Finite,
    },
});

class Theme extends Schema.Class<Theme, { readonly brand: unique symbol }>('Theme')({
    color: Color.FromInput,
    parts: Schema.Record(Schema.String, Part)
        .check(Schema.makeFilter((parts) => Record.keys(parts).every(Schema.is(PartName)), { expected: 'part names an unescaped ASCII class selector reads' }))
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
}) {
    static readonly Part = Part;
    static readonly Schemes = Schemes;
    static readonly Finding = Finding;

    static readonly paint = ({ space, coords: [first, second, third], alpha }: Color): string =>
        Color.of(space, [first ?? 0, second ?? 0, third ?? 0], alpha ?? 1)
            .to(Color.gamuts.sRGB.space)
            .toCss({ format: 'rgba_number' });

    static readonly adaptiveCss = ({ light, ...schemes }: Schemes): string => print([...browser(light), ...Record.collect(schemes, (scheme, theme) => media('prefers-color-scheme', scheme, browser(theme))).flat()]);

    toCss(): string {
        return print(rules(this, painted));
    }

    tone(role: keyof Pick<Part, 'fill' | 'stroke'>, part?: string): Color {
        const held = Option.fromUndefinedOr(part).pipe(
            Option.flatMap((name) => Record.get(this.parts, name)),
            Option.getOrUndefined,
        );
        const resolved = held?.[role] ?? held?.color ?? this.color;
        return resolved.withAlpha(Number.multiplyAll([resolved.alpha ?? 1, ...PAINTS[role].map((opacity) => held?.[opacity] ?? 1)]));
    }

    verify(backdrops: Array.NonEmptyReadonlyArray<Color>, level: Parameters<Color['margin']>[1] = Color.levels.ui): readonly (typeof Finding.Type)[] {
        const inks = [
            { part: Option.none<string>(), property: 'color' as const, color: this.color },
            ...Record.collect(this.parts, (name, part) =>
                Struct.keys(PAINTS).flatMap((property) =>
                    Option.fromUndefinedOr(part[property]).pipe(
                        Option.map((color) => ({ part: Option.some(name), property, color: color.withAlpha(Number.multiplyAll([color.alpha ?? 1, ...PAINTS[property].map((opacity) => part[opacity] ?? 1)])) })),
                        Option.toArray,
                    ),
                ),
            ).flat(),
        ];
        return Array.cartesianWith(
            inks,
            Array.map(backdrops, (color, index) => ({ color, index })),
            (ink, backdrop) =>
                Struct.keys(level).flatMap((algorithm) =>
                    Option.fromUndefinedOr(level[algorithm]).pipe(
                        Option.map((minimum) => Finding.cases.Contrast.make({ part: ink.part, property: ink.property, backdrop: backdrop.index, algorithm, contrast: Math.abs(ink.color.contrast(backdrop.color, algorithm)), minimum })),
                        Option.toArray,
                    ),
                ),
        )
            .flat()
            .filter(({ contrast, minimum }) => toPrecision(contrast, defaults.precision) < minimum);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const painted: Serialize = (value) => Option.some(Predicate.isNumber(value) ? `${value}` : Theme.paint(value));

const rule = (selector: CssNodePlain, part: Part, serialize: Serialize): readonly CssNodePlain[] =>
    Array.match(
        Struct.keys(Part.fields).flatMap((key) => Option.toArray(Option.all({ property: Option.flatMap(PROPERTIES, Record.get(key)), value: Option.flatMap(Option.fromUndefinedOr(part[key]), serialize) }))),
        {
            onEmpty: () => [],
            onNonEmpty: (declarations) => [
                {
                    type: 'Rule',
                    prelude: { type: 'SelectorList', children: [{ type: 'Selector', children: [selector] }] },
                    block: { type: 'Block', children: declarations.map(({ property, value }) => ({ type: 'Declaration', important: false, property, value: { type: 'Raw', value } })) },
                },
            ],
        },
    );

const rules = (theme: Theme, serialize: Serialize): readonly CssNodePlain[] => [
    ...rule({ type: 'TypeSelector', name: 'svg' }, { color: theme.color }, serialize),
    ...Array.sortWith(Record.toEntries(theme.parts), ([name]) => name, Order.String).flatMap(([name, part]) => rule({ type: 'ClassSelector', name }, part, serialize)),
];

const media = (name: string, value: string, children: readonly CssNodePlain[]): readonly AtrulePlain[] =>
    Array.match(children, {
        onEmpty: () => [],
        onNonEmpty: (block) => [
            {
                type: 'Atrule',
                name: 'media',
                prelude: { type: 'AtrulePrelude', children: [{ type: 'MediaQueryList', children: [{ type: 'MediaQuery', modifier: null, mediaType: null, condition: { type: 'Condition', kind: 'media', children: [{ type: 'Feature', kind: 'media', name, value: { type: 'Identifier', name: value } }] } }] }] },
                block: { type: 'Block', children: [...block] },
            },
        ],
    });

const browser = (theme: Theme): readonly CssNodePlain[] => [
    ...rules(theme, painted),
    ...media(
        'color-gamut',
        'p3',
        rules(theme, (value) => (Predicate.isNumber(value) || value.inGamut(Color.gamuts.sRGB.space) ? Option.none() : Option.some(value.to(Color.gamuts.P3.space).toCss()))),
    ),
];

const print = (children: readonly CssNodePlain[]): string => generate(fromPlainObject({ type: 'StyleSheet', children: [...children] }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
