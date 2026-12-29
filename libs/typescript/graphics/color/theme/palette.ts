import { Array, Effect, Record, Schema, Struct } from 'effect';
import { Color } from '#/color';
import type { ColorScheme } from '#/theme/scheme';

// --- [VALUES] --------------------------------------------------------------------------

const DEGREES = new Intl.NumberFormat('en', { style: 'unit', unit: 'degree', unitDisplay: 'narrow', signDisplay: 'exceptZero' });

// --- [TYPES] ---------------------------------------------------------------------------

const Spread = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 180, exclusiveMinimum: true, exclusiveMaximum: true }));

const Harmony = Schema.TaggedUnion({ Complementary: {}, Triadic: {}, Analogous: { angle: Spread }, SplitComplementary: { angle: Spread } });

const Swatch = Schema.Struct({
    name: Schema.String,
    value: Schema.TaggedUnion({ Color: { color: Color }, Cmyk: Struct.Record(['c', 'm', 'y', 'k'], Color.UnitInterval), Gray: { gray: Color.UnitInterval } }),
    kind: Schema.Literals(['global', 'spot', 'process']).pipe(Schema.withConstructorDefault(Effect.succeed('process' as const))),
});

const Group = Schema.Struct({ name: Schema.String, swatches: Schema.Array(Swatch) });

class Palette extends Schema.Class<Palette, { readonly brand: unique symbol }>('Palette')({ name: Schema.optionalKey(Schema.String), groups: Schema.Array(Group).pipe(Schema.withConstructorDefault(Effect.succeed([]))), swatches: Schema.Array(Swatch).pipe(Schema.withConstructorDefault(Effect.succeed([]))) }) {
    static readonly Swatch = Swatch;
    static readonly Group = Group;
    static readonly Harmony = Harmony;

    static readonly fromColors = (colors: Iterable<Color>): Palette => Palette.make({ swatches: Array.fromIterable(colors).map((color) => Swatch.make({ name: color.toHex(), value: { _tag: 'Color', color } })) });

    static readonly fromHarmony = (seed: Color, rule: typeof Harmony.Type): Palette => {
        const turns = Harmony.match(rule, { Complementary: () => [0, 180], Triadic: () => [0, 120, 240], Analogous: ({ angle }) => [-angle, 0, angle], SplitComplementary: ({ angle }) => [0, 180 - angle, 180 + angle] });
        return Palette.make({ name: rule._tag, swatches: turns.map((turn) => Swatch.make({ name: DEGREES.format(turn), value: { _tag: 'Color', color: seed.withOklch({ hue: (hue) => hue + turn }).to(seed.space) } })) });
    };

    static readonly fromScheme = (scheme: ColorScheme): Palette => {
        const tokens = scheme.tokens();
        return Palette.make({ groups: Struct.keys(scheme.viewing).map((mode) => ({ name: mode, swatches: Record.collect(tokens, (token, pair) => Swatch.make({ name: token, value: { _tag: 'Color', color: pair[mode] }, kind: 'global' })) })) });
    };

    get allSwatches(): readonly (typeof Swatch.Type)[] {
        return [...this.swatches, ...this.groups.flatMap((group) => group.swatches)];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Palette };
