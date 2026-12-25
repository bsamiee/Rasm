import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { Array, Effect, Number, Option, pipe, Record, Schema, SchemaGetter, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PAINTS = { fill: ['opacity', 'fillOpacity'], stroke: ['opacity', 'strokeOpacity'], color: ['opacity'], stopColor: [], floodColor: [], lightingColor: [] } as const;
const OPACITIES = Array.dedupe(Object.values(PAINTS).flat());
const RGBA = { format: 'rgba_number' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Mode = Schema.Literals(Struct.keys(AdaptiveColor.fields));
const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const PartName = Schema.String.check(Schema.isPattern(/^-?[A-Z_a-z][\w\-]*$/v, { expected: 'a name an unescaped ASCII class selector reads' }));
const Part = Schema.Struct({ ...Struct.Record(Struct.keys(PAINTS), Schema.optionalKey(AdaptiveColor.Input)), ...Struct.Record(OPACITIES, Schema.optionalKey(Unit)) }).check(Schema.isMinProperties(1));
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
        const selectMode = (color: AdaptiveColor) => (mode === undefined ? color : AdaptiveColor.of(color[mode]));
        const colorRules = rules(this, (part) => [...colorsOf(part).map(([property, color]) => [property, selectMode(color).map(inSrgb).toCss(RGBA)] as const), ...opacitiesOf(part)]);
        const wideGamutRules = rules(this, (part) =>
            colorsOf(part)
                .filter(([, color]) => isWide(selectMode(color)))
                .map(([property, color]) => [
                    property,
                    selectMode(color)
                        .map((side) => side.to(Color.gamuts.P3.space))
                        .toCss(),
                ]),
        );
        const isLive = mode === undefined && this.modes.length > 1;
        return [isLive ? `svg:root{color-scheme:${Mode.literals.join(' ')}}` : '', colorRules, wideGamutRules === '' ? '' : `@media (color-gamut:p3){${wideGamutRules}}`].join('');
    }

    verify(backdrops: Array.NonEmptyReadonlyArray<AdaptiveColor>, requirement: typeof Color.ContrastRequirement.Type = Color.contrastRequirements.ui): readonly (typeof Finding.Type)[] {
        const paints = this.colors().map(({ part, property, color }) => ({ part, property, color: withOpacity(color, property, Option.getOrUndefined(Option.flatMap(part, (name) => Record.get(this.parts, name)))) }));
        return pipe(
            Array.Do,
            Array.bind('mode', () => (backdrops.some(({ isAdaptive }) => isAdaptive) ? Mode.literals : this.modes)),
            Array.bind('paint', () => paints),
            Array.bind('placement', () => Array.map(backdrops, (background, backdrop) => ({ background, backdrop }))),
            Array.bind('required', () => Struct.keys(requirement).flatMap((algorithm) => Array.fromNullishOr(requirement[algorithm]).map((minimum) => ({ algorithm, minimum })))),
            Array.let('contrast', ({ mode, paint, placement, required }) => Math.abs(paint.color[mode].contrast(placement.background[mode], { algorithm: required.algorithm }))),
            Array.filter(({ contrast, required }) => contrast < required.minimum),
            Array.map(({ mode, paint: { part, property }, placement: { backdrop }, required, contrast }) => Finding.cases.Contrast.make({ mode, part, property, backdrop, contrast, ...required })),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const inSrgb = ({ space, coords: [first, second, third], alpha }: Color): Color => Color.of(space, [first ?? 0, second ?? 0, third ?? 0], alpha ?? 0).to(Color.gamuts.sRGB.space);

const colorsOf = (part: typeof Part.Type) => Struct.keys(PAINTS).flatMap((property) => Array.fromNullishOr(part[property]).map((color) => [property, color] as const));

const isWide = ({ light, dark }: AdaptiveColor): boolean => ![light, dark].every((color) => color.inGamut(Color.gamuts.sRGB.space));

const opacitiesOf = (part: typeof Part.Type) => OPACITIES.flatMap((property) => Array.fromNullishOr(part[property]).map((opacity) => [property, `${opacity}`] as const));

const withOpacity = (color: AdaptiveColor, role: keyof typeof PAINTS, part: typeof Part.Type | undefined): AdaptiveColor => color.map((side) => side.withAlpha(Number.multiplyAll([side.alpha ?? 0, ...PAINTS[role].map((key) => part?.[key] ?? 1)])));

const rules = ({ color, parts }: IconTheme, declare: (part: typeof Part.Type) => readonly (readonly [property: string, value: string])[]): string =>
    Record.toEntries<string, typeof Part.Type>({ svg: { color }, ...Record.mapKeys(parts, (name) => `.${name}`) })
        .map(([selector, part]) => ({ selector, declarations: declare(part).map(([property, value]) => `${String.kebabCase(property)}:${value}`) }))
        .filter(({ declarations }) => declarations.length > 0)
        .map(({ selector, declarations }) => `${selector}{${declarations.join(';')}}`)
        .join('');

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconTheme };
