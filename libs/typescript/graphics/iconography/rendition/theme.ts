import { Color } from '@rasm/color/color';
import { Array, Effect, Number, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';
import { type CssNodePlain, fromPlainObject, generate, lexer } from '#css-tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Serialize = (value: Color | number) => Option.Option<string>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPACITIES = ['opacity', 'fillOpacity', 'strokeOpacity'] as const;
const PAINTS = { fill: ['opacity', 'fillOpacity'], stroke: ['opacity', 'strokeOpacity'], color: ['opacity'], stopColor: [], floodColor: [], lightingColor: [] } as const satisfies Record<string, readonly (typeof OPACITIES)[number][]>;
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
        algorithm: Schema.Literals(Struct.keys(Color.Contrast.fields)),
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

    static readonly adaptiveCss = (schemes: Schemes): string => {
        const wide = rules(schemes, (value) => (Predicate.isNumber(value) || value.inGamut(Color.gamuts.sRGB.space) ? Option.none() : Option.some(value.to(Color.gamuts.P3.space).toCss())));
        return print([
            ...rule(
                [
                    { type: 'TypeSelector', name: 'svg' },
                    { type: 'PseudoClassSelector', name: 'root', children: null },
                ],
                [{ property: 'color-scheme', value: Struct.keys(Schemes.fields).join(' ') }],
            ),
            ...rules(schemes, painted),
            ...Array.match(wide, {
                onEmpty: () => [],
                onNonEmpty: (children): readonly CssNodePlain[] => [
                    {
                        type: 'Atrule',
                        name: 'media',
                        prelude: {
                            type: 'AtrulePrelude',
                            children: [{ type: 'MediaQueryList', children: [{ type: 'MediaQuery', modifier: null, mediaType: null, condition: { type: 'Condition', kind: 'media', children: [{ type: 'Feature', kind: 'media', name: 'color-gamut', value: { type: 'Identifier', name: 'p3' } }] } }] }],
                        },
                        block: { type: 'Block', children: [...children] },
                    },
                ],
            }),
        ]);
    };

    toCss(): string {
        return print(rules({ light: this, dark: this }, painted));
    }

    tone(role: keyof Pick<Part, 'fill' | 'stroke'>, part?: string): Color {
        const held = Option.fromUndefinedOr(part).pipe(
            Option.flatMap((name) => Record.get(this.parts, name)),
            Option.getOrUndefined,
        );
        const resolved = held?.[role] ?? held?.color ?? this.color;
        return resolved.withAlpha(Number.multiplyAll([resolved.alpha ?? 1, ...PAINTS[role].map((opacity) => held?.[opacity] ?? 1)]));
    }

    verify(backdrops: Array.NonEmptyReadonlyArray<Color>, level: typeof Color.Contrast.Type = Color.levels.ui): readonly (typeof Finding.Type)[] {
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
                        Option.filter((minimum) => !ink.color.meetsMinimum([backdrop.color], { [algorithm]: minimum })),
                        Option.map((minimum) => Finding.cases.Contrast.make({ part: ink.part, property: ink.property, backdrop: backdrop.index, algorithm, contrast: Math.abs(ink.color.contrast(backdrop.color, algorithm)), minimum })),
                        Option.toArray,
                    ),
                ),
        ).flat();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const painted: Serialize = (value) => Option.some(Predicate.isNumber(value) ? `${value}` : Theme.paint(value));

const rule = (selector: readonly CssNodePlain[], declarations: readonly { readonly property: string; readonly value: string }[]): readonly CssNodePlain[] =>
    Array.match(declarations, {
        onEmpty: () => [],
        onNonEmpty: (declared) => [
            {
                type: 'Rule',
                prelude: { type: 'SelectorList', children: [{ type: 'Selector', children: [...selector] }] },
                block: { type: 'Block', children: declared.map(({ property, value }) => ({ type: 'Declaration', important: false, property, value: { type: 'Raw', value } })) },
            },
        ],
    });

const paints = (light: Part, dark: Part, serialize: Serialize) =>
    [
        ...Struct.keys(PAINTS).map((key) => {
            const day = light[key];
            const night = dark[key];
            const left = Option.flatMap(Option.fromUndefinedOr(day), serialize);
            const value = Option.match(night === undefined || day?.equals(night) === true ? Option.none() : Option.some(night), {
                onNone: () => left,
                onSome: (color) => {
                    const right = serialize(color);
                    return Option.map(Option.firstSomeOf([left, right]), () => `light-dark(${day === undefined ? 'currentColor' : Option.getOrElse(left, () => Theme.paint(day))}, ${Option.getOrElse(right, () => Theme.paint(color))})`);
                },
            });
            return [key, value] as const;
        }),
        ...OPACITIES.map((key) => [key, Option.flatMap(Option.fromUndefinedOr(light[key] ?? dark[key]), serialize)] as const),
    ].flatMap(([key, value]) => Option.toArray(Option.all({ property: Option.flatMap(PROPERTIES, Record.get(key)), value })));

const rules = ({ light, dark }: Schemes, serialize: Serialize): readonly CssNodePlain[] => [
    ...rule([{ type: 'TypeSelector', name: 'svg' }], paints({ color: light.color }, { color: dark.color }, serialize)),
    ...Array.sort(Array.union(Record.keys(light.parts), Record.keys(dark.parts)), Order.String).flatMap((name) => rule([{ type: 'ClassSelector', name }], paints(light.parts[name] ?? {}, dark.parts[name] ?? {}, serialize))),
];

const print = (children: readonly CssNodePlain[]): string => generate(fromPlainObject({ type: 'StyleSheet', children: [...children] }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
