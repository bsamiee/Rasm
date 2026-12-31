import { Array, Cause, Context, Data, Effect, Exit, type Fiber, Formatter, Match, Number, Option, Record, Result, Schema, type Stream, Struct } from 'effect';
import { McpSchema } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = McpSchema.InternalError | Cause.NoSuchElementError;
type Outcome = McpSchema.CallToolResult | McpSchema.InputRequired;

const Count = Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)));
const Notice = Schema.Struct({ sequence: Schema.Natural, event: Schema.Json, key: Schema.OptionFromOptionalKey(Schema.String) });
const Running = Schema.Struct({ call: Schema.Natural, tool: Schema.String });

const Stored = Schema.Struct({
    state: Schema.JsonObject.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    dropped: Count,
    notices: Schema.Array(Notice).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    calls: Count,
    used: Count,
    running: Schema.Array(Running).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
});

class HandleState extends Data.Class<
    Omit<typeof Stored.Type, 'running' | 'state'> & {
        readonly values: Context.Context<never>;
        readonly undecoded: (typeof Stored.Type)['state'];
        readonly deferred: readonly ((state: HandleState) => HandleState)[];
        readonly blocks: readonly McpSchema.ContentBlock[];
        readonly inProgress: number;
        readonly running: readonly (typeof Running.Type & { readonly fiber: Fiber.Fiber<Outcome, Failure>; readonly ends: Stream.Stream<Schema.Json> })[];
    }
> {
    static readonly Running = Running;
    static readonly Stored = Stored;

    static readonly #shared = Struct.keys(Struct.omit(Stored.fields, ['state', 'running']));
    static readonly #storedFields = ['values', 'undecoded', 'running', ...HandleState.#shared] as const;

    static readonly empty = HandleState.restore(Schema.decodeSync(Stored)({}), 0, 0);

    static restore(stored: typeof Stored.Type, last: number, limit: number) {
        const state = new HandleState({ ...Struct.pick(stored, HandleState.#shared), values: Context.empty(), undecoded: stored.state, deferred: [], blocks: [], inProgress: 0, running: [] });
        return stored.running.reduce((current, call, index) => current.finish(call, Exit.interrupt(), { sequence: last + index + 1, limit }), state);
    }

    static readonly describe = (job: typeof Running.Type) => Struct.pick(job, Struct.keys(Running.fields));
    static readonly storesAlike = (before: HandleState, next: HandleState) => HandleState.#storedFields.every((field) => before[field] === next[field]);

    store(values: Schema.JsonObject): typeof Stored.Type {
        return { ...Struct.pick(this, HandleState.#shared), state: { ...this.undecoded, ...values }, running: this.running.map(HandleState.describe) };
    }

    with(change: Partial<ConstructorParameters<typeof HandleState>[0]>) {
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
        return Array.isReadonlyArrayEmpty(this.deferred) ? this : this.deferred.reduce<HandleState>((next, step) => step(next), this.with({ deferred: [] }));
    }

    finish({ call, tool }: typeof Running.Type, exit: Exit.Exit<Outcome, Failure>, delivery: { readonly sequence: number; readonly limit: number }): HandleState {
        const running = this.running.filter((job) => job.call !== call);
        const report = (fields: Schema.JsonObject, blocks: readonly McpSchema.ContentBlock[] = []) => this.with({ running, blocks: [...this.blocks, ...blocks] }).deliver(Option.some({ notice: { event: { finished: { call, tool, ...fields } } } }), delivery);
        return Exit.match(exit, {
            onSuccess: (outcome) =>
                Match.value(outcome).pipe(
                    Match.when(isInputRequired, () => report({ inputRequired: true })),
                    Match.orElse(({ content, isError, structuredContent }) => {
                        const [text, media] = Array.partition(content, (block) => (block.type === 'text' ? Result.succeed(block.text) : Result.fail(block)));
                        return report({ ...(isError === true && { isError: true }), ...(isJsonObject(structuredContent) ? { result: structuredContent } : Record.getSomes({ text: Option.liftPredicate(text, Array.isReadonlyArrayNonEmpty) })) }, media);
                    }),
                ),
            onFailure: (cause) => {
                const fields = Cause.hasInterruptsOnly(cause) ? { interrupted: true } : { isError: true, text: Cause.prettyErrors(cause).map((error) => Formatter.format(error)) };
                return Option.exists(Cause.findErrorOption(cause), Cause.isNoSuchElementError) ? this.with({ running }) : report(fields);
            },
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isInputRequired = Schema.is(McpSchema.InputRequired);
const isJsonObject = Schema.is(Schema.JsonObject);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HandleState };
