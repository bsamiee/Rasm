import { Array, Cause, Context, Data, Effect, Exit, type Fiber, Formatter, Match, Number, Option, Record, Result, Schema, type Stream, Struct } from 'effect';
import { McpSchema } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type Outcome = McpSchema.CallToolResult | McpSchema.InputRequired;
type Failure = McpSchema.InternalError | Cause.NoSuchElementError;

const Running = Schema.Struct({ call: Schema.Natural, tool: Schema.String });
const Notice = Schema.Struct({ sequence: Schema.Natural, event: Schema.Json, key: Schema.OptionFromOptionalKey(Schema.String) });
const Stored = Schema.Struct({
    state: Schema.JsonObject.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    dropped: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
    notices: Schema.Array(Notice).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    calls: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
    used: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
    running: Schema.Array(Running).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
});

class HandleState extends Data.Class<
    Pick<typeof Stored.Type, 'dropped' | 'notices' | 'calls' | 'used'> & {
        readonly values: Context.Context<never>;
        readonly undecoded: Record.ReadonlyRecord<string, Schema.Json>;
        readonly deferred: readonly ((state: HandleState) => HandleState)[];
        readonly blocks: readonly McpSchema.ContentBlock[];
        readonly inProgress: number;
        readonly running: readonly (typeof Running.Type & { readonly fiber: Fiber.Fiber<Outcome, Failure>; readonly ends: Stream.Stream<Schema.Json> })[];
    }
> {
    static readonly Running = Running;
    static readonly Stored = Stored;
    static readonly empty = new HandleState({ values: Context.empty(), undecoded: {}, dropped: 0, deferred: [], notices: [], blocks: [], calls: 0, used: 0, inProgress: 0, running: [] });
    static readonly #storedFields = ['values', 'undecoded', 'dropped', 'notices', 'calls', 'used', 'running'] as const;

    static readonly storesAlike = (before: HandleState, next: HandleState) => HandleState.#storedFields.every((field) => before[field] === next[field]);

    with(change: Partial<Pick<HandleState, 'values' | 'undecoded' | 'dropped' | 'notices' | 'calls' | 'used' | 'deferred' | 'blocks' | 'inProgress' | 'running'>>) {
        return new HandleState({ ...this, ...change });
    }

    deliver(routed: Option.Option<{ readonly notice?: { readonly event: Schema.Json; readonly key?: string | undefined } | undefined; readonly state?: Context.Context<never> | undefined }>, { sequence, limit }: { readonly sequence: number; readonly limit: number }): HandleState {
        return Option.match(routed, {
            onNone: () => this,
            onSome: ({ notice, state = this.values }) => {
                const notices = notice === undefined ? this.notices : Array.sortWith([...this.notices.filter(({ key }) => !Option.exists(key, (noticeKey) => noticeKey === notice.key)), Notice.make({ sequence, event: notice.event, key: Option.fromUndefinedOr(notice.key) })], Struct.get('sequence'), Number.Order);
                const droppedCount = Number.max(notices.length - limit, 0);
                return state === this.values && notices === this.notices ? this : this.with({ values: state, dropped: this.dropped + droppedCount, notices: Array.drop(notices, droppedCount) });
            },
        });
    }

    settle(): HandleState {
        return this.deferred.reduce<HandleState>((next, step) => step(next), this.with({ deferred: [] }));
    }

    without(ended: number): HandleState {
        return this.with({ running: this.running.filter(({ call }) => call !== ended) });
    }

    finish({ call, tool }: typeof Running.Type, exit: Exit.Exit<Outcome, Failure>, delivery: { readonly sequence: number; readonly limit: number }): HandleState {
        const { fields, blocks } = Exit.match(exit, {
            onSuccess: (outcome) =>
                Match.value(outcome).pipe(
                    Match.when(isInputRequired, () => ({ fields: { inputRequired: true }, blocks: [] })),
                    Match.orElse(({ content, isError, structuredContent }) => {
                        const [text, media] = Array.partition(content, (block) => (block.type === 'text' ? Result.succeed(block.text) : Result.fail(block)));
                        return { fields: { ...(isError === true && { isError: true }), ...(isJsonObject(structuredContent) ? { result: structuredContent } : Record.getSomes({ text: Option.liftPredicate(text, Array.isReadonlyArrayNonEmpty) })) }, blocks: media };
                    }),
                ),
            onFailure: (cause) => ({ fields: Cause.hasInterruptsOnly(cause) ? { interrupted: true } : { isError: true, text: Cause.prettyErrors(cause).map((error) => Formatter.format(error)) }, blocks: [] }),
        });
        return this.without(call)
            .with({ blocks: [...this.blocks, ...blocks] })
            .deliver(Option.some({ notice: { event: { finished: { call, tool, ...fields } } } }), delivery);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isInputRequired = Schema.is(McpSchema.InputRequired);
const isJsonObject = Schema.is(Schema.JsonObject);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HandleState };
