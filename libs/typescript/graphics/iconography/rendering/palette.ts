import { type Color, clampRgb, formatRgb, parse, rgb, wcagContrast } from 'culori';
import { Array, Effect, Order, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLOR_PROPERTIES = ['fill', 'stroke', 'color', 'stopColor', 'floodColor', 'lightingColor'] as const;
const OPACITY_PROPERTIES = ['opacity', 'fillOpacity', 'strokeOpacity'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const ClassName = Schema.String.check(Schema.isPattern(/^-?[_a-zA-Z][_a-zA-Z0-9-]*$/u));
const RgbColor = Schema.Struct({ mode: Schema.Literal('rgb'), r: Unit, g: Unit, b: Unit, alpha: Schema.optionalKey(Unit) });
const ColorInput = Schema.declare((value): value is string | Color => typeof value === 'string' || (Predicate.isObject(value) && 'mode' in value && typeof value['mode'] === 'string'));
const ColorSchema = ColorInput.pipe(
    Schema.decodeTo(RgbColor, {
        decode: SchemaGetter.transformEffect((given, options) =>
            Effect.try({
                try: () => {
                    const parsed = typeof given === 'string' ? parse(given.trim()) : given;
                    return parsed === undefined ? undefined : rgb(parsed);
                },
                catch: (cause) => new SchemaIssue.InvalidValue({ expected: 'a valid CSS color or culori Color', cause }, given, options),
            }).pipe(
                Effect.flatMap((converted) => {
                    if (converted === undefined || !Number.isFinite(converted.r) || !Number.isFinite(converted.g) || !Number.isFinite(converted.b)) {
                        return Effect.fail(new SchemaIssue.InvalidValue({ expected: 'a valid CSS color or culori Color' }, given, options));
                    }
                    const { r, g, b, alpha } = clampRgb(converted);
                    return Effect.succeed({ mode: 'rgb' as const, r, g, b, ...(alpha === undefined || alpha === 1 ? {} : { alpha }) });
                }),
            ),
        ),
        encode: SchemaGetter.transform((color) => formatRgb(color)),
    }),
);
const Part = Schema.Struct({
    ...Struct.Record(COLOR_PROPERTIES, Schema.optionalKey(ColorSchema)),
    ...Struct.Record(OPACITY_PROPERTIES, Schema.optionalKey(Unit)),
}).check(Schema.isMinProperties(1));

class Palette extends Schema.Class<Palette, { readonly brand: unique symbol }>('Palette')({
    color: ColorSchema,
    parts: Schema.Record(ClassName, Part).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
}) {
    // --- [SCHEMAS]

    static readonly Color = ColorSchema;
    static readonly Part = Part;

    // --- [OPERATIONS]

    static readonly adaptiveCss = ({ light, dark }: { readonly light: Palette; readonly dark: Palette }) => `${light.toCss()}\n@media (prefers-color-scheme: dark) {\n${dark.toCss()}\n}`;

    toCss(): string {
        const rules = Array.sortWith(Record.toEntries(this.parts), ([name]) => name, Order.String).map(([name, part]) => {
            const declarations = [
                ...Array.filterMap(COLOR_PROPERTIES, (key) => {
                    const shade = part[key];
                    return shade === undefined ? Result.failVoid : Result.succeed(`${String.kebabCase(key)}: ${formatRgb(shade)}`);
                }),
                ...Array.filterMap(OPACITY_PROPERTIES, (key) => {
                    const level = part[key];
                    return level === undefined ? Result.failVoid : Result.succeed(`${String.kebabCase(key)}: ${level}`);
                }),
            ];
            return `.${name} { ${declarations.join('; ')} }`;
        });
        return [`svg { color: ${formatRgb(this.color)} }`, ...rules].join('\n');
    }

    contrast(background: Omit<Palette['color'], 'alpha'>): number {
        const alpha = this.color.alpha ?? 1;
        const composited = {
            mode: 'rgb' as const,
            r: background.r * (1 - alpha) + this.color.r * alpha,
            g: background.g * (1 - alpha) + this.color.g * alpha,
            b: background.b * (1 - alpha) + this.color.b * alpha,
        };
        return wcagContrast(composited, background);
    }

    meetsNonTextContrast(background: Omit<Palette['color'], 'alpha'>, minimum = 3): boolean {
        return this.contrast(background) >= minimum;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Palette };
