import { Effect, Option, Record, Schema, SchemaIssue, SchemaTransformation, Struct } from 'effect';
import type { Box } from '#/primitives/box';

// --- [VALUES] --------------------------------------------------------------------------

const CENTIMETERS_PER_INCH = 2.54;
const PER_INCH = { cm: CENTIMETERS_PER_INCH, mm: CENTIMETERS_PER_INCH * 10, Q: CENTIMETERS_PER_INCH * 40, in: 1, pc: 6, pt: 72, px: 96 } as const;
const GRAMMAR = new RegExp(String.raw`^[\t\n\f\r ]*([+-]?(?:\d+(?:\.\d+)?|\.\d+)(?:e[+-]?\d+)?)(?:(${Struct.keys(PER_INCH).join('|')})|(%))?[\t\n\f\r ]*$`, 'iu');

// --- [TYPES] ---------------------------------------------------------------------------

const Unit = Schema.Literals(Struct.keys(PER_INCH));

const Percentage = Schema.TaggedStruct('Percentage', { value: Schema.Finite });

class Length extends Schema.TaggedClass<Length, { readonly brand: unique symbol }>()('Length', { value: Schema.Finite, unit: Unit }) {
    static readonly Percentage = Percentage;
    static readonly Css = Schema.String.pipe(
        Schema.decodeTo(
            Schema.Union([Length, Percentage]),
            SchemaTransformation.transformEffect({
                decode: (text, options) =>
                    Option.match(Option.fromNullishOr(GRAMMAR.exec(text)), {
                        onNone: () => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'CSS absolute length or percentage' }, text, options)),
                        onSome: ([, digits, name = 'px', percentage]) => {
                            const value = Number(digits);
                            return Effect.succeed(percentage === undefined ? { _tag: 'Length' as const, value, unit: Unit.literals.find((literal) => literal.toLowerCase() === name.toLowerCase()) ?? 'px' } : { _tag: 'Percentage' as const, value });
                        },
                    }),
                encode: (length) => Effect.succeed(length._tag === 'Percentage' ? `${length.value}%` : `${length.value}${length.unit}`),
            }),
        ),
    );

    static readonly of = (value: number, unit: typeof Unit.Type): Length => Length.make({ value, unit });
    static readonly natural = ({ width, height, viewBox }: { readonly width: Option.Option<typeof Length.Css.Type>; readonly height: Option.Option<typeof Length.Css.Type>; readonly viewBox: Option.Option<Box> }): Option.Option<typeof Box.Size.Type> => {
        const given = Record.map({ width, height }, (side) => Option.flatMap(side, (length) => (length._tag === 'Length' && length.value >= 0 ? Option.some(length.to('px')) : Option.none())));
        const frame = Option.filter(viewBox, (box) => !box.isEmpty);
        const side = (along: keyof typeof given, across: keyof typeof given) => Option.orElse(given[along], () => Option.map(frame, (box) => Option.match(given[across], { onNone: () => box[along], onSome: (other) => (other * box[along]) / box[across] })));
        return Option.all({ width: side('width', 'height'), height: side('height', 'width') });
    };

    to(unit: typeof Unit.Type): number {
        return (this.value / PER_INCH[this.unit]) * PER_INCH[unit];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Length };
