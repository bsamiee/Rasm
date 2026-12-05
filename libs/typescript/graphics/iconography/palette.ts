import { blend, type Color, clampRgb, formatRgb, rgb, wcagContrast } from 'culori';
import { Array, Effect, Order, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXPECTED_COLOR = 'a valid CSS color or culori Color';

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const ColorSchema = Schema.declare((value): value is string | Color => Predicate.isString(value) || (Predicate.hasProperty(value, 'mode') && Predicate.isString(value.mode)), { expected: EXPECTED_COLOR }).pipe(
    Schema.decodeTo(Schema.Struct({ mode: Schema.Literal('rgb'), r: Unit, g: Unit, b: Unit, alpha: Schema.optionalKey(Unit) }), {
        decode: SchemaGetter.transformEffect((given, options) => {
            const invalid = (cause?: unknown) => new SchemaIssue.InvalidValue({ expected: EXPECTED_COLOR, ...(cause === undefined ? {} : { cause }) }, given, options);
            return Effect.try({ try: () => rgb(Predicate.isString(given) ? given.trim() : given), catch: invalid }).pipe(
                Effect.filterOrFail(Predicate.isNotUndefined, () => invalid()),
                Effect.filterOrFail(
                    ({ r, g, b }) => Number.isFinite(r) && Number.isFinite(g) && Number.isFinite(b),
                    () => invalid(),
                ),
                Effect.map((color) => {
                    const { r, g, b, alpha } = clampRgb(color);
                    return { mode: 'rgb' as const, r, g, b, ...(alpha === undefined || alpha === 1 ? {} : { alpha }) };
                }),
            );
        }),
        encode: SchemaGetter.transform((color) => formatRgb(color)),
    }),
);
const Part = Schema.Struct({
    ...Struct.Record(['fill', 'stroke', 'color', 'stopColor', 'floodColor', 'lightingColor'], Schema.optionalKey(ColorSchema)),
    ...Struct.Record(['opacity', 'fillOpacity', 'strokeOpacity'], Schema.optionalKey(Unit)),
}).check(Schema.isMinProperties(1));

class Palette extends Schema.Class<Palette, { readonly brand: unique symbol }>('Palette')({
    color: ColorSchema,
    parts: Schema.Record(Schema.String.check(Schema.isPattern(/^-?[_a-zA-Z][_a-zA-Z0-9-]*$/u)), Part).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
}) {
    // --- [SCHEMAS]

    static readonly Color = ColorSchema;

    // --- [OPERATIONS]

    static readonly adaptiveCss = ({ light, dark }: { readonly light: Palette; readonly dark: Palette }) => `${light.toCss()}\n@media (prefers-color-scheme: dark) {\n${dark.toCss()}\n}`;

    toCss() {
        const rules = Array.sortWith(Record.toEntries(this.parts), ([name]) => name, Order.String).map(([name, part]) => {
            const declarations = Array.filterMap(Struct.keys(Part.fields), (key) => {
                const value = part[key];
                return value === undefined ? Result.failVoid : Result.succeed(`${String.kebabCase(key)}: ${Predicate.isNumber(value) ? value : formatRgb(value)}`);
            });
            return `.${name} { ${declarations.join('; ')} }`;
        });
        return [`svg { color: ${formatRgb(this.color)} }`, ...rules].join('\n');
    }

    contrast(background: Omit<Palette['color'], 'alpha'>) {
        return wcagContrast(blend([{ ...background, alpha: 1 }, { ...this.color }]), background);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Palette };
