import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Option, Schema, SchemaGetter, pipe } from 'effect';
import { Color } from '#/color';

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [MODELS] --------------------------------------------------------------------------

const Depth = Schema.TaggedUnion({ Indexed: { bits: Schema.Literals([4, 8]) }, Direct: { bits: Schema.Literal(24) } });

class Terminal extends Schema.Class<Terminal, { readonly brand: unique symbol }>('Terminal')({
    depth: Schema.Union([Depth.cases.Indexed.fields.bits, Depth.cases.Direct.fields.bits]).pipe(
        Schema.decodeTo(Depth, { decode: SchemaGetter.transform((bits) => (bits === Depth.cases.Direct.fields.bits.literal ? Depth.cases.Direct.make({ bits }) : Depth.cases.Indexed.make({ bits }))), encode: SchemaGetter.transform(({ bits }) => bits) }),
    ),
    reported: Color.Css.pipe(Schema.OptionFromNullOr, Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
}) {
    // --- [SCHEMAS]

    static readonly Code = Schema.TaggedUnion({ Indexed: { index: Schema.Int, color: Color }, Direct: { color: Color } });

    // --- [PALETTE]

    static readonly #xterm = pipe(
        Array.cartesianWith(Array.cartesian(LEVELS, LEVELS), LEVELS, ([red, green], blue) => [red, green, blue] as const),
        Array.prependAll(SYSTEM),
        Array.appendAll(
            Array.map(
                Array.makeBy(24, (step) => 8 + 10 * step),
                (level) => [level, level, level] as const,
            ),
        ),
        Array.map(([red, green, blue]) => Color.of(spaces.sRGB, [red / 255, green / 255, blue / 255])),
    );

    get palette(): Array.NonEmptyReadonlyArray<Color> {
        return Array.map(Terminal.#xterm, (fallback, index) => Option.getOrElse(this.reported[index] ?? Option.none(), () => fallback));
    }

    // --- [QUANTIZATION]

    quantize(color: Color, { background, level = {}, separation }: Omit<NonNullable<Parameters<Color['nearest']>[1]>, 'method'> = {}) {
        const shown = color.compositeOver(background).toGamut({ space: spaces.sRGB });
        const direct = Option.fromUndefinedOr(background).pipe(
            Option.filter((backdrop) => shown.margin([backdrop], level) < 1),
            Option.match({ onNone: () => shown, onSome: (backdrop) => shown.withContrast([backdrop], { level }).toGamut({ space: spaces.sRGB }) }),
        );
        return Depth.match(this.depth, {
            Indexed: ({ bits }) => {
                const [fallbacks] = Array.splitAtNonEmpty(Terminal.#xterm, 2 ** bits);
                const prefix = Array.map(fallbacks, (fallback, index) => {
                    const reported = this.reported[index] ?? Option.none();
                    return { color: Option.getOrElse(reported, () => fallback), index, known: index >= SYSTEM.length || Option.isSome(reported) };
                });
                const known = prefix.filter((candidate) => candidate.known);
                const candidates = Array.isReadonlyArrayNonEmpty(known) ? known : prefix;
                const nearest = Array.headNonEmpty(
                    direct.nearest(
                        Array.map(candidates, (candidate) => candidate.color),
                        { method: 'OK', background, level, separation },
                    ),
                );
                return Terminal.Code.cases.Indexed.make({ index: Array.getUnsafe(candidates, nearest.index).index, color: nearest.color });
            },
            Direct: () => Terminal.Code.cases.Direct.make({ color: direct }),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Terminal };
