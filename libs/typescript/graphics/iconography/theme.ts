import { Color } from '@rasm/color/color';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Order, Predicate, Record, Result, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
class Part extends Schema.Opaque<Part>()(
    Schema.Struct({
        ...Struct.Record(['fill', 'stroke', 'color', 'stopColor', 'floodColor', 'lightingColor'], Schema.optionalKey(Color.FromInput)),
        ...Struct.Record(['opacity', 'fillOpacity', 'strokeOpacity'], Schema.optionalKey(Unit)),
    }).check(Schema.isMinProperties(1)),
) {}
const PartName = Schema.String.check(Schema.isPattern(/^-?[_a-zA-Z][_a-zA-Z0-9-]*$/u));

class Theme extends Schema.Class<Theme, { readonly brand: unique symbol }>('Theme')({
    color: Color.FromInput,
    parts: Schema.Record(PartName, Part).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
}) {
    static readonly adaptiveCss = ({ light, dark }: { readonly light: Theme; readonly dark: Theme }): string => `${light.toCss()}\n@media (prefers-color-scheme: dark) {\n${dark.toCss()}\n}`;

    toCss(): string {
        const rules = Array.sortWith(Record.toEntries(this.parts), ([name]) => name, Order.String).map(
            ([name, part]) =>
                `.${name} { ${Array.filterMap(Struct.keys(Part.fields), (key) => {
                    const value = part[key];
                    return value === undefined ? Result.failVoid : Result.succeed(`${String.kebabCase(key)}: ${Predicate.isNumber(value) ? value : formatSrgb(value)}`);
                }).join('; ')} }`,
        );
        return [`svg { color: ${formatSrgb(this.color)} }`, ...rules].join('\n');
    }

    contrast(background: Color): number {
        return this.color.contrast(background);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatSrgb = (color: Color): string => color.to(spaces.sRGB).toCss({ format: color.alpha !== null && color.alpha < 1 ? 'rgba_number' : 'rgb_number', inGamut: true });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
