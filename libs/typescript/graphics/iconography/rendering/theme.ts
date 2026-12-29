import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { Array, Effect, Number, Option, Record, Schema, SchemaGetter, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PAINTS = { fill: ['opacity', 'fillOpacity'], stroke: ['opacity', 'strokeOpacity'], color: ['opacity'], stopColor: [], floodColor: [], lightingColor: [] } as const;
const OPACITIES = Array.dedupe(Object.values(PAINTS).flat());
const RGBA = { format: 'rgba_number' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Mode = Schema.Literals(Struct.keys(AdaptiveColor.fields));
const PartName = Schema.String.check(Schema.isPattern(/^-?[A-Z_a-z][\w\-]*$/v, { expected: 'a name an unescaped ASCII class selector reads' }));
const Part = Schema.Struct({ ...Struct.Record(Struct.keys(PAINTS), Schema.optionalKey(AdaptiveColor.Input)), ...Struct.Record(OPACITIES, Schema.optionalKey(Color.UnitInterval)) }).check(Schema.isMinProperties(1));
const Finding = Schema.TaggedUnion({
    Contrast: { mode: Mode, part: Schema.Option(PartName), property: Schema.Literals(Struct.keys(PAINTS)), backdrop: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)), algorithm: Schema.Literals(Struct.keys(Color.ContrastRequirement.fields)), contrast: Schema.Finite, minimum: Schema.Finite },
});

class IconTheme extends Schema.Class<IconTheme, { readonly brand: unique symbol }>('IconTheme')({
    color: AdaptiveColor.Input,
    parts: Schema.Record(Schema.String, Part)
        .check(Schema.isPropertyNames(PartName))
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
}) {
    static readonly Mode = Mode;
    static readonly Part = Part;
    static readonly PartName = PartName;
    static readonly Finding = Finding;
    static readonly Input = Schema.Union([Schema.toType(IconTheme), IconTheme, AdaptiveColor.Input]).pipe(Schema.decodeTo(Schema.toType(IconTheme), { decode: SchemaGetter.transform((input) => ('parts' in input ? input : IconTheme.of(input))), encode: SchemaGetter.passthrough() }));

    static readonly of = (color: Color | AdaptiveColor, parts: IconTheme['parts'] = {}): IconTheme => IconTheme.make({ color: 'light' in color ? color : AdaptiveColor.of(color), parts });

    static readonly toRgba = (color: Color): string => inSrgb(color).toCss(RGBA);

    get modes(): readonly (typeof Mode.Type)[] {
        return this.colors().some(({ color }) => color.isAdaptive) ? Mode.literals : ['light'];
    }

    get isWide(): boolean {
        return this.colors().some(({ color }) => isWide(color));
    }

    colors(): readonly { readonly part: Option.Option<string>; readonly property: keyof typeof PAINTS; readonly color: AdaptiveColor }[] {
        return [{ part: Option.none(), property: 'color', color: this.color }, ...Record.toEntries(this.parts).flatMap(([name, part]) => colorsOf(part).map(([property, color]) => ({ part: Option.some(name), property, color })))];
    }

    mapColors(f: (color: AdaptiveColor, property: keyof typeof PAINTS, part?: string) => AdaptiveColor): IconTheme {
        return IconTheme.make({ color: f(this.color, 'color'), parts: Record.map(this.parts, (part, name) => ({ ...part, ...Record.fromEntries(colorsOf(part).map(([property, color]) => [property, f(color, property, name)])) })) });
    }

    colorOf(role: keyof Pick<typeof Part.Type, 'fill' | 'stroke'>, part?: string): AdaptiveColor {
        const style = part === undefined ? undefined : this.parts[part];
        return withOpacity(style?.[role] ?? style?.color ?? this.color, role, style);
    }

    toCss(mode?: typeof Mode.Type): string {
        const rules = Record.toEntries<string, typeof Part.Type>({ svg: { color: this.color }, ...Record.mapKeys(this.parts, (name) => `.${name}`) }).map(([selector, part]) => {
            const paints = colorsOf(part).map(([property, color]) => ({ name: String.kebabCase(property), color: mode === undefined ? color : AdaptiveColor.of(color[mode]) }));
            const rule = (declarations: readonly string[]) => (declarations.length === 0 ? '' : `${selector}{${declarations.join(';')}}`);
            return {
                live: paints.some(({ color }) => color.isAdaptive),
                srgb: rule([...paints.map(({ name, color }) => `${name}:${color.map(inSrgb).toCss(RGBA)}`), ...OPACITIES.flatMap((property) => Array.fromNullishOr(part[property]).map((opacity) => `${String.kebabCase(property)}:${opacity}`))]),
                p3: rule(paints.filter(({ color }) => isWide(color)).map(({ name, color }) => `${name}:${color.map((side) => side.to(Color.gamuts.P3.space)).toCss()}`)),
            };
        });
        const wide = rules.map(Struct.get('p3')).join('');
        return [rules.some(Struct.get('live')) ? `svg:root{color-scheme:${Mode.literals.join(' ')}}` : '', rules.map(Struct.get('srgb')).join(''), wide === '' ? '' : `@media (color-gamut:p3){${wide}}`].join('');
    }

    verify(backdrops: Array.NonEmptyReadonlyArray<AdaptiveColor>, requirement: typeof Color.ContrastRequirement.Type = Color.contrastRequirements.ui): readonly (typeof Finding.Type)[] {
        const paints = this.colors().map(({ part, property, color }) => ({ part, property, color: withOpacity(color, property, Option.getOrUndefined(Option.flatMap(part, (name) => Record.get(this.parts, name)))) }));
        const modes = backdrops.some(({ isAdaptive }) => isAdaptive) ? Mode.literals : this.modes;
        return modes.flatMap((mode) => {
            const backgrounds = backdrops.map((pair) => pair[mode]);
            return paints.flatMap(({ color, part, property }) =>
                color[mode]
                    .readings(backgrounds, { requirement })
                    .filter(({ reached, required }) => reached < required)
                    .map(({ index, measure, required, reached }) => Finding.cases.Contrast.make({ mode, part, property, backdrop: index, algorithm: measure, contrast: reached, minimum: required }))
                    .toArray(),
            );
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const inSrgb = ({ space, coords: [first, second, third], alpha }: Color): Color => Color.of(space, [first ?? 0, second ?? 0, third ?? 0], alpha ?? 0).to(Color.gamuts.sRGB.space);

const colorsOf = (part: typeof Part.Type) => Struct.keys(PAINTS).flatMap((property) => Array.fromNullishOr(part[property]).map((color) => [property, color] as const));

const isWide = ({ light, dark }: AdaptiveColor): boolean => ![light, dark].every((color) => color.inGamut(Color.gamuts.sRGB.space));

const withOpacity = (color: AdaptiveColor, role: keyof typeof PAINTS, part: typeof Part.Type | undefined): AdaptiveColor => color.map((side) => side.withAlpha(Number.multiplyAll([side.alpha ?? 0, ...PAINTS[role].map((key) => part?.[key] ?? 1)])));

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconTheme };
