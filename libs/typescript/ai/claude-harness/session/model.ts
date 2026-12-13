import { Context, flow, Layer, Data, type Effect, type Record, type Stream } from 'effect';
import { makeModel } from '#/host/model';

// --- [TYPES] ---------------------------------------------------------------------------

type ModelService = ReturnType<typeof makeModel>;
type ParsedReply = Effect.Success<ReturnType<ModelService['completeJson']>>;
type ForkParsedReply = Effect.Success<ReturnType<ModelService['forkJson']>>;
interface ParsedEnum extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Exclude<ParsedReply, { readonly _tag: 'Answered' }> | (Omit<Extract<ParsedReply, { readonly _tag: 'Answered' }>, 'value'> & Record.ReadonlyRecord<'value', this['A']>);
}
interface ForkParsedEnum extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Exclude<ForkParsedReply, { readonly _tag: 'Answered' }> | (Omit<Extract<ForkParsedReply, { readonly _tag: 'Answered' }>, 'value'> & Record.ReadonlyRecord<'value', this['A']>);
}

// --- [SERVICES] ------------------------------------------------------------------------

class Model extends Context.Service<Model, ModelService>()('@rasm/claude-harness/session/model') {
    static readonly layer = flow(makeModel, Layer.succeed(Model));
    static readonly Reply = Data.taggedEnum<Effect.Success<ReturnType<ModelService['complete']>>>();
    static readonly ForkReply = Data.taggedEnum<Effect.Success<ReturnType<ModelService['fork']>>>();
    static readonly Parsed = Data.taggedEnum<ParsedEnum>();
    static readonly ForkParsed = Data.taggedEnum<ForkParsedEnum>();
    static readonly StreamEvent = Data.taggedEnum<Stream.Success<ReturnType<ModelService['stream']>>>();
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Model };
