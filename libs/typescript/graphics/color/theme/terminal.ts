import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Option, Result, Schema, SchemaGetter, pipe } from 'effect';
import { Color } from '#/color';

// --- [VALUES] --------------------------------------------------------------------------

const ansi = (level: number) =>
    Array.makeBy(8, (bits) => {
        const channel = (mask: number) => ((bits & mask) === 0 ? 0 : level);
        return [channel(1), channel(2), channel(4)] as const;
    });

const SYSTEM = [...ansi(205).with(4, [0, 0, 238]).with(7, [229, 229, 229]), ...ansi(255).with(0, [127, 127, 127]).with(4, [92, 92, 255])];

const LEVELS = Array.prepend(
    Array.makeBy(5, (step) => 95 + 40 * step),
    0,
);

// --- [TYPES] ---------------------------------------------------------------------------

const Depth = Schema.TaggedUnion({ Indexed: { bits: Schema.Literals([4, 8]) }, Direct: { bits: Schema.Literal(24) } });

class ColorTerminal extends Schema.Class<ColorTerminal, { readonly brand: unique symbol }>('ColorTerminal')({
    depth: Schema.Union([Depth.cases.Indexed.fields.bits, Depth.cases.Direct.fields.bits]).pipe(
        Schema.decodeTo(Depth, { decode: SchemaGetter.transform((bits) => (bits === Depth.cases.Direct.fields.bits.literal ? Depth.cases.Direct.make({ bits }) : Depth.cases.Indexed.make({ bits }))), encode: SchemaGetter.transform(({ bits }) => bits) }),
    ),
    reported: Color.Css.pipe(Schema.OptionFromNullOr, Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
}) {
    static readonly Code = Schema.TaggedUnion({ Indexed: { index: Schema.Int, color: Color }, Direct: { color: Color } });

    static readonly #xterm = pipe(
        Array.cartesianWith(Array.cartesian(LEVELS, LEVELS), LEVELS, ([red, green], blue) => [red, green, blue] as const),
        Array.prependAll(SYSTEM),
        Array.appendAll(
            Array.makeBy(256 - SYSTEM.length - LEVELS.length ** 3, (step) => {
                const level = 8 + 10 * step;
                return [level, level, level] as const;
            }),
        ),
        Array.map(([red, green, blue]) => Color.of(spaces.sRGB, [red / 255, green / 255, blue / 255])),
    );

    get palette(): Array.NonEmptyReadonlyArray<Color> {
        return Array.map(ColorTerminal.#xterm, (fallback, index) => Option.getOrElse(this.reported[index] ?? Option.none(), () => fallback));
    }

    quantize(color: Color, { background, requirement = {}, separation }: Omit<NonNullable<Parameters<Color['nearest']>[1]>, 'method'> = {}) {
        const opaque = color.compositeOver(background).toGamut({ space: spaces.sRGB });
        const direct = Option.fromUndefinedOr(background).pipe(
            Option.filter((backdrop) => opaque.margin([backdrop], { requirement }) < 1),
            Option.match({ onNone: () => opaque, onSome: (backdrop) => Result.getOrElse(opaque.withContrast([backdrop], { requirement }), ({ closest = opaque }) => closest).toGamut({ space: spaces.sRGB }) }),
        );
        return Depth.match(this.depth, {
            Indexed: ({ bits }) => {
                const [fallbacks] = Array.splitAtNonEmpty(ColorTerminal.#xterm, 2 ** bits);
                const prefix = Array.map(fallbacks, (fallback, index) => {
                    const reported = this.reported[index] ?? Option.none();
                    return { color: Option.getOrElse(reported, () => fallback), index, isKnown: index >= SYSTEM.length || Option.isSome(reported) };
                });
                const knownColors = prefix.filter((candidate) => candidate.isKnown);
                const candidates = Array.isReadonlyArrayNonEmpty(knownColors) ? knownColors : prefix;
                const nearest = Array.headNonEmpty(
                    direct.nearest(
                        Array.map(candidates, (candidate) => candidate.color),
                        { method: 'OK', background, requirement, separation },
                    ),
                );
                return ColorTerminal.Code.cases.Indexed.make({ index: Array.getUnsafe(candidates, nearest.index).index, color: nearest.color });
            },
            Direct: () => ColorTerminal.Code.cases.Direct.make({ color: direct }),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorTerminal };
