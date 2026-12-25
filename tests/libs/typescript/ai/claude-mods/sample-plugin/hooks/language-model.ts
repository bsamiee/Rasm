import { EngineLanguageModel } from '@rasm/claude-mods/session/engine-language-model';
import { Array, type Duration, Effect, Schema, Stream, Struct } from 'effect';
import { Chat, LanguageModel, type Prompt } from 'effect/ai';
import { swatches } from '#/sample-plugin/hooks/swatches';

// --- [TYPES] ---------------------------------------------------------------------------

type ModelOptions = Parameters<typeof EngineLanguageModel.layer>[0];

const Colors = Schema.Struct({ count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 9 })), names: Schema.Array(Schema.String.check(Schema.isMinLength(3), Schema.isMaxLength(8))).check(Schema.isMinLength(2), Schema.isMaxLength(4)), shares: Schema.Record(Schema.String, Schema.Finite) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ask = (options?: ModelOptions, prompt = 'Choose a color.') => LanguageModel.generateText({ prompt }).pipe(Effect.provide(EngineLanguageModel.layer(options)));

const languageModel = {
    colors: (options: ModelOptions) => LanguageModel.generateObject({ prompt: 'Choose colors.', schema: Colors }).pipe(Effect.map(Struct.get('value')), Effect.provide(EngineLanguageModel.layer(options))),
    text: (options?: ModelOptions) => Effect.map(ask(options), ({ text, usage }) => ({ text, tokens: usage.outputTokens.total })),
    textWithin: (limit: Duration.Input, options: ModelOptions, prompt: string) => ask(options, prompt).pipe(Effect.map(Struct.get('text')), Effect.timeoutOption(limit)),
    converse: (options: ModelOptions, prompt: Prompt.RawInput, toolChoice: 'auto' | 'none' | 'required' | { readonly oneOf: readonly 'swatch'[]; readonly mode?: 'required' }, steps = 1) =>
        Chat.fromPrompt(prompt).pipe(
            Effect.flatMap((chat) => Effect.forEach(Array.range(1, steps), () => chat.generateText({ prompt: [], toolkit: swatches.toolkit, toolChoice }))),
            Effect.map(Array.flatMap(Struct.get('content'))),
            Effect.provide([swatches.layer, EngineLanguageModel.layer(options)]),
        ),
    stream: (options: ModelOptions) =>
        LanguageModel.streamText({ prompt: 'Choose a color.' }).pipe(
            Stream.map((part) => (part.type === 'text-delta' ? part.delta : part.type)),
            Stream.runCollect,
            Effect.provide(EngineLanguageModel.layer(options)),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { languageModel };
