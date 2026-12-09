import { Array, Effect, Option, Record, Schema, SchemaIssue, SchemaParser, SchemaTransformation, Struct } from 'effect';
import type { Box } from '#/primitives/box';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CENTIMETERS_PER_INCH = 2.54;
const PER_INCH = { cm: CENTIMETERS_PER_INCH, mm: CENTIMETERS_PER_INCH * 10, Q: CENTIMETERS_PER_INCH * 40, in: 1, pc: 6, pt: 72, px: 96 } as const;
const GRAMMAR = new RegExp(String.raw`^[\t\n\f\r ]*([+-]?(?:\d+(?:\.\d+)?|\.\d+)(?:e[+-]?\d+)?)(?:(${Struct.keys(PER_INCH).join('|')})|(%))?[\t\n\f\r ]*$`, 'iu');

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Literals(Struct.keys(PER_INCH));

const Cases = Schema.TaggedUnion({
    Absolute: { value: Schema.Finite, unit: Unit },
    Percentage: { value: Schema.Finite },
});

const Length = Object.assign(Cases, {
    Css: Schema.String.pipe(
        Schema.decodeTo(
            Cases,
            SchemaTransformation.transformEffect({
                decode: (text, options) =>
                    Option.match(Option.fromNullishOr(GRAMMAR.exec(text)), {
                        onNone: () => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'CSS absolute length or percentage' }, text, options)),
                        onSome: ([, value, unit = 'px', percentage]) =>
                            SchemaParser.decodeUnknownEffect(Cases)(percentage === undefined ? { _tag: 'Absolute', value: Number(value), unit: Option.getOrUndefined(Array.findFirst(Unit.literals, (literal) => literal.toLowerCase() === unit.toLowerCase())) } : { _tag: 'Percentage', value: Number(value) }, options),
                    }),
                encode: (length) => Effect.succeed(Cases.match(length, { Absolute: ({ value, unit }) => `${String(value)}${unit}`, Percentage: ({ value }) => `${String(value)}%` })),
            }),
        ),
    ),
    to: (length: typeof Cases.cases.Absolute.Type, unit: typeof Unit.Type): number => (length.value / PER_INCH[length.unit]) * PER_INCH[unit],
    natural: ({ width, height, viewBox }: { readonly width: Option.Option<typeof Cases.Type>; readonly height: Option.Option<typeof Cases.Type>; readonly viewBox: Option.Option<Box> }): Option.Option<typeof Box.Size.Type> => {
        const given = Record.map({ width, height }, (length) =>
            length.pipe(
                Option.filter(Cases.guards.Absolute),
                Option.map((absolute) => Length.to(absolute, 'px')),
                Option.filter((pixels) => pixels >= 0),
            ),
        );
        const frame = Option.filter(viewBox, (box) => !box.isEmpty);
        const side = (along: keyof typeof given, across: keyof typeof given) => Option.orElse(given[along], () => Option.map(frame, (box) => Option.match(given[across], { onNone: () => box[along], onSome: (other) => (other * box[along]) / box[across] })));
        return Option.all({ width: side('width', 'height'), height: side('height', 'width') });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Length };
