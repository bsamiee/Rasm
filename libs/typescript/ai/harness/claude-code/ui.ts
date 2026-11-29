import type { AskOptions, RasterProps } from 'claude-code';
import { Array, Context, Data, Effect, Match, Option, PlatformError, Record, Result, Schema } from 'effect';
import { Engine } from '#/engine';
import type { makeDraft, makePanes, makePlaced, makeTheme } from '#/host/ui';

// --- [TYPES] ---------------------------------------------------------------------------

interface Choice<L extends string> {
    readonly label: L;
    readonly description?: string;
    readonly preview?: string;
}
type Question<L extends string> = Required<Pick<AskOptions, 'header'>> &
    Pick<AskOptions, 'multiSelect'> & {
        readonly question: string;
        readonly options: readonly [Choice<L>, Choice<L>] | readonly [Choice<L>, Choice<L>, Choice<L>] | readonly [Choice<L>, Choice<L>, Choice<L>, Choice<L>];
    };
type Answer<L> = Data.TaggedEnum<{
    Picked: { readonly labels: Array.NonEmptyReadonlyArray<L>; readonly other: Option.Option<string>; readonly notes: Option.Option<string> };
    Other: { readonly text: string };
    Noted: { readonly notes: string };
    Declined: object;
}>;
interface Answers extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Answer<this['A']>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSET = 0x01_00_00_00;
const PARTS = /(?<=^|, )(?:"(?:[^"\\]|\\.)*"(?=, |$)|(?:(?!, )[^])*)/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Answer = Data.taggedEnum<Answers>();
const Answered = Schema.Struct({ answers: Schema.Record(Schema.String, Schema.String), annotations: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ notes: Schema.optionalKey(Schema.String), unanswered: Schema.optionalKey(Schema.String) }))) });
const Quoted = Schema.fromJsonString(Schema.String);

// --- [SERVICES] ------------------------------------------------------------------------

class Draft extends Context.Service<Draft, ReturnType<typeof makeDraft>>()('@rasm/claude-code/ui/Draft') {}
class Panes extends Context.Service<Panes, ReturnType<typeof makePanes>>()('@rasm/claude-code/ui/Panes') {}
class Placed extends Context.Service<Placed, ReturnType<typeof makePlaced>>()('@rasm/claude-code/ui/Placed') {
    static readonly paint = (props: Omit<RasterProps, 'cells'>, cell: (column: number, row: number) => { readonly glyph: string; readonly foreground?: number; readonly background?: number }): RasterProps => ({
        ...props,
        cells: new Uint8Array(Uint32Array.from(Array.makeBy(props.columns * props.rows, (index) => cell(index % props.columns, Math.trunc(index / props.columns))).flatMap(({ glyph, foreground = UNSET, background = UNSET }) => [glyph.codePointAt(0) ?? 0, foreground, background])).buffer).toBase64(),
    });
}
class Theme extends Context.Service<Theme, ReturnType<typeof makeTheme>>()('@rasm/claude-code/ui/Theme') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = <L extends string>({ options, multiSelect }: Question<L>, text: string, notes: Option.Option<string>): Answer<L> => {
    const labels = Record.fromIterableWith(options, ({ label }): readonly [string, L] => [label, label]);
    const reply = multiSelect === true ? text.matchAll(PARTS).map(([part]) => Option.getOrElse(Schema.decodeOption(Quoted)(part), () => part)) : [text];
    const [picked, typed] = Array.partition(reply, (part) => Result.fromOption(Record.get(labels, part), () => part));
    return Array.match(picked, {
        onNonEmpty: (chosen) => Answer.Picked({ labels: chosen, other: Option.map(Option.liftPredicate(typed, Array.isReadonlyArrayNonEmpty), Array.join(', ')), notes }),
        onEmpty: () => Option.match(notes, { onSome: (noted) => Answer.Noted({ notes: noted }), onNone: () => Answer.Other({ text: Array.join(typed, ', ') }) }),
    });
};
const ask = Effect.fnUntraced(function* <const L extends string>(question: Question<L>) {
    const engine = yield* Engine;
    const called = yield* engine.callTool({ tool: 'AskUserQuestion', input: { questions: [{ ...question, multiSelect: question.multiSelect ?? false, options: question.options.map((choice) => ({ description: '', ...choice })) }] } });
    const reply = Option.map(Schema.decodeUnknownOption(Answered)(called.result), ({ answers, annotations }) => ({ text: answers[question.question], ...annotations?.[question.question] }));
    const refusal = { module: 'agent', method: 'call' } as const;
    return yield* Match.value({ ...called, said: Option.getOrUndefined(reply) }).pipe(
        Match.whenOr({ deny: Match.string }, { said: { unanswered: Match.string } }, () => Effect.succeed(Answer.Declined<L>())),
        Match.when({ isError: true }, ({ text }) => PlatformError.badArgument({ ...refusal, description: text })),
        Match.when({ said: { text: Match.string } }, ({ said: { text, notes } }) => Effect.succeed(read(question, text, Option.fromUndefinedOr(notes)))),
        Match.orElse(({ result }) => PlatformError.systemError({ ...refusal, _tag: 'InvalidData', pathOrDescriptor: question.question, description: 'no answer', cause: result })),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Answer, ask, Draft, Panes, Placed, Theme };
