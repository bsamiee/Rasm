import { type Array, Data, type Option } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Answer<L> = Data.TaggedEnum<{ Picked: { readonly labels: Array.NonEmptyReadonlyArray<L>; readonly other: Option.Option<string>; readonly notes: Option.Option<string> }; Other: { readonly text: string; readonly notes: Option.Option<string> }; Noted: { readonly notes: string }; Declined: object }>;

interface AnswerDefinition extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Answer<this['A']>;
}

const Answer = Data.taggedEnum<AnswerDefinition>();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Answer };
