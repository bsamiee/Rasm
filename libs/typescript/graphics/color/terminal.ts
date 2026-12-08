import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Option, Schema, SchemaGetter, pipe } from 'effect';
import { Color } from '#/color';

// --- [CONSTANTS] -----------------------------------------------------------------------

const XTERM = {
    system: [
        [0, 0, 0],
        [205, 0, 0],
        [0, 205, 0],
        [205, 205, 0],
        [0, 0, 238],
        [205, 0, 205],
        [0, 205, 205],
        [229, 229, 229],
        [127, 127, 127],
        [255, 0, 0],
        [0, 255, 0],
        [255, 255, 0],
        [92, 92, 255],
        [255, 0, 255],
        [0, 255, 255],
        [255, 255, 255],
    ],
    cube: { side: 6, base: 55, step: 40 },
    gray: { count: 24, base: 8, step: 10 },
} as const;

const LEVELS = Array.makeBy(XTERM.cube.side, (step) => (step === 0 ? 0 : XTERM.cube.base + XTERM.cube.step * step));

// --- [MODELS] --------------------------------------------------------------------------

const Depth = Schema.TaggedUnion({ Indexed: { bits: Schema.Literals([4, 8]) }, Direct: { bits: Schema.Literal(24) } });

class Terminal extends Schema.Class<Terminal, { readonly brand: unique symbol }>('Terminal')({
    depth: Schema.Union([Depth.cases.Indexed.fields.bits, Depth.cases.Direct.fields.bits]).pipe(
        Schema.decodeTo(Depth, {
            decode: SchemaGetter.transform((bits) => (Schema.is(Depth.cases.Direct.fields.bits)(bits) ? Depth.cases.Direct.make({ bits }) : Depth.cases.Indexed.make({ bits }))),
            encode: SchemaGetter.transform(({ bits }) => bits),
        }),
    ),
    reported: Color.Css.pipe(Schema.OptionFromNullOr, Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
}) {
    // --- [SCHEMAS]

    static readonly Code = Schema.TaggedUnion({ Indexed: { index: Schema.Int, color: Color }, Direct: { color: Color } });

    // --- [PALETTE]

    static readonly #xterm = pipe(
        XTERM.system,
        Array.appendAll(Array.cartesianWith(Array.cartesian(LEVELS, LEVELS), LEVELS, ([red, green], blue) => [red, green, blue] as const)),
        Array.appendAll(
            Array.map(
                Array.makeBy(XTERM.gray.count, (step) => XTERM.gray.base + XTERM.gray.step * step),
                (level) => [level, level, level] as const,
            ),
        ),
        Array.map(([red, green, blue]) => Color.of(spaces.sRGB, [red / 255, green / 255, blue / 255])),
    );

    get palette(): Array.NonEmptyReadonlyArray<Color> {
        return Array.map(Terminal.#xterm, (fallback, index) => Option.getOrElse(this.#reported(index), () => fallback));
    }

    #reported(index: number): Option.Option<Color> {
        return Option.flatten(Array.get(this.reported, index));
    }

    // --- [QUANTIZATION]

    quantize(color: Color, { background, level = {}, separation }: Omit<NonNullable<Parameters<Color['nearest']>[1]>, 'method'> = {}) {
        const shown = color.compositeOver(background).toGamut({ space: spaces.sRGB });
        const direct = Option.fromUndefinedOr(background).pipe(
            Option.filter((backdrop) => shown.margin([backdrop], level) < 1),
            Option.match({
                onNone: () => shown,
                onSome: (backdrop) => shown.withContrast([backdrop], { level }).toGamut({ space: spaces.sRGB }),
            }),
        );
        return Depth.match(this.depth, {
            Indexed: ({ bits }) => {
                const [prefix] = Array.splitAtNonEmpty(
                    Array.map(this.palette, (entry, index) => ({ color: entry, index })),
                    2 ** bits,
                );
                const known = prefix.filter(({ index }) => index >= XTERM.system.length || Option.isSome(this.#reported(index)));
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
