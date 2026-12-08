import { Digits } from '@rasm/format/digits';
import { Array, Effect, Number, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { Tag } from '#/font/tag';
import { Direction } from '#/text/direction';

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Language = Schema.String.check(Schema.makeFilter((tag: string) => Result.isSuccess(Result.try(() => Intl.getCanonicalLocales(tag))), { expected: 'a BCP 47 language tag' })).pipe(
    Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: (tag) => Intl.getCanonicalLocales(tag)[0] ?? tag, encode: (tag) => tag })),
);
const Leading = Schema.TaggedUnion({
    Normal: {},
    Auto: { ratio: Positive.annotate({ description: 'Line height over the largest size on the line' }) },
    Fixed: { em: Positive.annotate({ description: 'Baseline to baseline distance in em of size' }) },
    Extents: { ratio: Positive.annotate({ description: 'Ratio over prior line descent plus current line ascent, marks included' }).pipe(Schema.withConstructorDefault(Effect.succeed(1))) },
}).annotate({ description: 'Normal takes the face ascender, descender, and line gap' });
const Marks = Schema.Struct({
    x: Schema.Finite.annotate({ description: 'Em right of GDEF mark placement' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    y: Schema.Finite.annotate({ description: 'Em away from base, down for marks below base' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
});
const Kerning = Schema.Literals(['metrics', 'optical', 'none']).annotate({ description: 'metrics applies the face kerning, optical fits pairs by their outlines' });

class Partial extends Schema.Opaque<Partial>()(
    Schema.Struct({
        size: Positive,
        leading: Leading,
        features: Schema.Record(Tag, Schema.NullOr(Schema.Natural)),
        numberingSystem: Schema.OptionFromNullOr(Digits.System),
        marks: Marks.mapFields(Struct.map(Schema.optionalKey)),
        tracking: Schema.Finite,
        language: Schema.OptionFromNullOr(Language),
        direction: Schema.OptionFromNullOr(Direction.annotate({ description: 'Direction overriding the bidi class of each character, none when null' })),
        kerning: Kerning,
    })
        .mapFields(Struct.map(Schema.optionalKey))
        .annotate({ description: 'Absent keys, mark fields, and feature tags stay unchanged, null unsets' }),
) {}
class CharacterStyle extends Schema.Class<CharacterStyle, { readonly brand: unique symbol }>('CharacterStyle')({
    size: Positive.annotate({ description: 'Output units per em, 1 sets in em' }).pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    leading: Leading.pipe(Schema.withConstructorDefault(Effect.succeed(Leading.cases.Normal.make({})))),
    features: Schema.Record(Tag, Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    numberingSystem: Schema.OptionFromOptionalKey(Digits.System).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    marks: Marks.pipe(Schema.withConstructorDefault(Effect.succeed(Marks.make({})))),
    tracking: Schema.Finite.annotate({ description: 'Em added after each typographic character unit outside cursive scripts' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    language: Schema.OptionFromOptionalKey(Language).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    direction: Schema.OptionFromOptionalKey(Direction).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    kerning: Kerning.pipe(Schema.withConstructorDefault(Effect.succeed('metrics'))),
}) {
    static readonly Partial = Partial;
    static readonly merge = (style: CharacterStyle, change: Partial) =>
        CharacterStyle.makeEffect({
            ...style,
            ...Struct.evolve(change, {
                marks: (marks) => ({ ...style.marks, ...marks }),
                features: (features) => Record.filter({ ...style.features, ...features }, Predicate.isNotNull),
            }),
        }).pipe(Effect.mapError((issue) => new Schema.SchemaError(issue)));

    formatDigits(text: string) {
        const [end, pieces] = Array.mapAccum(text, 0, (target, character) => {
            const value = Option.match(this.numberingSystem, { onNone: () => character, onSome: (digits) => digits.format(character) });
            return [target + value.length, { value, offsets: Array.makeBy(character.length, (unit) => target + Number.clamp(value.length - 1, { minimum: 0, maximum: unit })) }] as const;
        });
        const offsets = [...pieces.flatMap(Struct.get('offsets')), end];
        return { text: pieces.map(Struct.get('value')).join(''), offset: (at: number) => offsets[at] ?? at };
    }
    lineHeight(face: { readonly ascender: number; readonly descender: number; readonly lineGap: number }, ink: { readonly ascent: number; readonly descent: number }) {
        return Leading.match(this.leading, {
            Normal: () => (face.ascender - face.descender + face.lineGap) * this.size,
            Auto: ({ ratio }) => ratio * this.size,
            Fixed: ({ em }) => em * this.size,
            Extents: ({ ratio }) => (ink.ascent + ink.descent) * ratio,
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterStyle };
