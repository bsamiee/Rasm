import type { ClassifyOptions, EngineInterface, ModelApiError, ModelCompleteRequest, ModelCompleteResult, ModelEffort, ModelForkRequest, ModelUsage } from 'claude-code';
import { Array, Data, Effect, Formatter, Function, Match, Option, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { HarnessError } from '#/errors';
import { HostCall } from '#/host/call';

// --- [TYPES] ---------------------------------------------------------------------------

type ReplyMeta = {
    readonly model: Option.Option<string>;
    readonly effort: Option.Option<ModelEffort>;
    readonly usage: ModelUsage;
};
type Unanswered = {
    ApiError: ReplyMeta & { readonly status: Option.Option<number>; readonly error: ModelApiError };
    EmptyReply: ReplyMeta;
    Aborted: ReplyMeta;
};
type Unforked = Data.TaggedEnum<{ NothingToFork: object }>;
type Reply = Data.TaggedEnum<Unanswered & { Answered: ReplyMeta & { readonly text: string; readonly isSchemaApplied: Option.Option<boolean> } }>;
type ForkReply = Reply | Unforked;
type Parsed<A> = Data.TaggedEnum<
    Unanswered & {
        Answered: ReplyMeta & { readonly value: A; readonly isSchemaApplied: Option.Option<boolean> };
        InvalidJson: ReplyMeta & { readonly detail: string; readonly rawText: string };
    }
>;
interface ParsedEnum extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Parsed<this['A']>;
}
type ForkParsed<A> = Parsed<A> | Unforked;
interface ForkParsedEnum extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: ForkParsed<this['A']>;
}
type StreamEvent = Data.TaggedEnum<{
    Chunk: { readonly text: string };
    Done: { readonly reply: Reply };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const JSON_FENCE = /```(?:json)?[ \t]*\r?\n/u;
const SCHEMA_MAP_KEYS: ReadonlySet<string> = new Set(['properties', '$defs', 'definitions', 'patternProperties', 'dependentSchemas']);
const SCHEMA_LIST_KEYS: ReadonlySet<string> = new Set(['anyOf', 'oneOf', 'allOf', 'prefixItems']);
const SCHEMA_CHILD_KEYS: ReadonlySet<string> = new Set(['items', 'additionalProperties', 'not', 'if', 'then', 'else', 'contains', 'propertyNames', 'unevaluatedProperties', 'unevaluatedItems']);
const STRIPPED_STRING_KEYWORDS: ReadonlySet<string> = new Set(['minLength', 'maxLength']);

// --- [MODELS] --------------------------------------------------------------------------

const Reply = Data.taggedEnum<Reply>();
const ForkReply = Data.taggedEnum<ForkReply>();
const Parsed = Data.taggedEnum<ParsedEnum>();
const ForkParsed = Data.taggedEnum<ForkParsedEnum>();
const StreamEvent = Data.taggedEnum<StreamEvent>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSchemaNode = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isReadonlyObject(value);
const sanitizeSchema = (node: Record.ReadonlyRecord<string, unknown>): Record<string, unknown> =>
    Record.fromEntries(
        Record.toEntries(node).flatMap(([key, value]) =>
            STRIPPED_STRING_KEYWORDS.has(key)
                ? []
                : ([
                      [
                          key,
                          Match.value({ map: SCHEMA_MAP_KEYS.has(key), list: SCHEMA_LIST_KEYS.has(key), child: SCHEMA_CHILD_KEYS.has(key), value }).pipe(
                              Match.when({ map: true, value: isSchemaNode }, ({ value: record }) => Record.map(record, (entry) => (isSchemaNode(entry) ? sanitizeSchema(entry) : entry))),
                              Match.when({ list: true, value: (input: unknown): input is readonly unknown[] => Array.isArray(input) }, ({ value: items }) => items.map((entry) => (isSchemaNode(entry) ? sanitizeSchema(entry) : entry))),
                              Match.when({ child: true, value: isSchemaNode }, ({ value: nested }) => sanitizeSchema(nested)),
                              Match.orElse(({ value: leaf }) => leaf),
                          ),
                      ],
                  ] as const),
        ),
    );
const toReply = (result: ModelCompleteResult): Reply =>
    Match.value(result).pipe(
        Match.when({ isAnswered: true }, ({ text, model, effort, usage, isSchemaApplied }) => Reply.Answered({ text, model: Option.fromUndefinedOr(model), effort: Option.fromUndefinedOr(effort), usage, isSchemaApplied: Option.fromUndefinedOr(isSchemaApplied) })),
        Match.when({ isAnswered: false, reason: 'api-error' }, ({ status, error, model, effort, usage }) => Reply.ApiError({ status: Option.fromNullOr(status), error, model: Option.fromUndefinedOr(model), effort: Option.fromUndefinedOr(effort), usage })),
        Match.when({ isAnswered: false, reason: 'empty-reply' }, ({ model, effort, usage }) => Reply.EmptyReply({ model: Option.fromUndefinedOr(model), effort: Option.fromUndefinedOr(effort), usage })),
        Match.when({ isAnswered: false, reason: 'aborted' }, ({ model, effort, usage }) => Reply.Aborted({ model: Option.fromUndefinedOr(model), effort: Option.fromUndefinedOr(effort), usage })),
        Match.exhaustive,
    );
const parse = <S extends Schema.Top & { readonly DecodingServices: never }>(schema: S, reply: Reply): Effect.Effect<Parsed<S['Type']>> =>
    Reply.$match(reply, {
        Answered: ({ text, model, effort, usage, isSchemaApplied }) => {
            const decode = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.toCodecJson(schema)));
            const applied = Option.contains(isSchemaApplied, true);
            const input = applied ? text : text.trim();
            const open = applied ? null : JSON_FENCE.exec(input);
            const start = open === null ? 0 : open.index + open[0].length;
            const outer = open?.index === 0 && input.length >= start + 3 && input.endsWith('```');
            const unwrapped = outer ? input.slice(start, -3).trim() : input;
            return decode(unwrapped).pipe(
                Effect.catch((firstError) => {
                    const closing = open === null ? -1 : input.indexOf('```', start);
                    const extracted = closing === -1 ? undefined : input.slice(start, closing).trim();
                    return extracted !== undefined && extracted !== unwrapped ? decode(extracted).pipe(Effect.mapError(() => firstError)) : Effect.fail(firstError);
                }),
                Effect.match({
                    onSuccess: (value) => Parsed.Answered<S['Type']>({ value, model, effort, usage, isSchemaApplied }),
                    onFailure: (err) => Parsed.InvalidJson<S['Type']>({ detail: Formatter.format(err), rawText: text, model, effort, usage }),
                }),
            );
        },
        ApiError: ({ status, error, model, effort, usage }) => Effect.succeed(Parsed.ApiError<S['Type']>({ status, error, model, effort, usage })),
        EmptyReply: ({ model, effort, usage }) => Effect.succeed(Parsed.EmptyReply<S['Type']>({ model, effort, usage })),
        Aborted: ({ model, effort, usage }) => Effect.succeed(Parsed.Aborted<S['Type']>({ model, effort, usage })),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeModel($: EngineInterface) {
    const complete = (request: ModelCompleteRequest): Effect.Effect<Reply, HarnessError> => HostCall.engine('model.complete', request.model, (signal) => $.model.complete(request, { signal })).pipe(Effect.map(toReply));
    const fork = (request: ModelForkRequest): Effect.Effect<ForkReply, HarnessError> =>
        HostCall.engine('model.fork', 'main', (signal) => $.model.fork(request, { signal })).pipe(
            Effect.map((result): ForkReply =>
                Match.value(result).pipe(
                    Match.when({ isAnswered: false, reason: 'nothing-to-fork' }, () => ForkReply.NothingToFork()),
                    Match.orElse(toReply),
                ),
            ),
        );
    return {
        complete,
        stream: (request: ModelCompleteRequest): Stream.Stream<StreamEvent, HarnessError> =>
            Stream.unwrap(
                Effect.gen(function* () {
                    const toError = (cause: unknown) => HarnessError.of({ _tag: 'Failed', event: 'model.complete' }, request.model, cause);
                    const signal = yield* Effect.abortSignal;
                    const feed = yield* Effect.acquireDisposable(
                        Effect.try({
                            try: () => {
                                const opened = $.model.stream(request, { signal });
                                opened.result.catch(Function.constVoid);
                                return opened;
                            },
                            catch: toError,
                        }),
                    );
                    return Stream.fromAsyncIterable(feed, toError).pipe(
                        Stream.map(({ text }): StreamEvent => StreamEvent.Chunk({ text })),
                        Stream.concat(Stream.fromEffect(Effect.tryPromise({ try: () => feed.result, catch: toError }).pipe(Effect.map((result): StreamEvent => StreamEvent.Done({ reply: toReply(result) }))))),
                    );
                }),
            ),
        completeJson: <S extends Schema.Top & { readonly DecodingServices: never }>(request: Omit<ModelCompleteRequest, 'schema'> & { readonly schema: S }): Effect.Effect<Parsed<S['Type']>, HarnessError> => {
            const document = Schema.toJsonSchemaDocument(request.schema, { onExcessProperty: 'error' });
            return complete({ ...Struct.omit(request, ['schema']), schema: sanitizeSchema(Record.isEmptyReadonlyRecord(document.definitions) ? document.schema : { ...document.schema, $defs: document.definitions }) }).pipe(Effect.flatMap((reply) => parse(request.schema, reply)));
        },
        fork,
        forkJson: <S extends Schema.Top & { readonly DecodingServices: never }>(request: ModelForkRequest & { readonly schema: S }): Effect.Effect<ForkParsed<S['Type']>, HarnessError> =>
            fork(Struct.omit(request, ['schema'])).pipe(Effect.flatMap((reply): Effect.Effect<ForkParsed<S['Type']>> => (reply._tag === 'NothingToFork' ? Effect.succeed(ForkParsed.NothingToFork<S['Type']>()) : parse(request.schema, reply)))),
        classify: <const L extends readonly [string, string, ...string[]]>(text: string, labels: L, options?: ClassifyOptions): Effect.Effect<Option.Option<L[number]>, HarnessError> =>
            HostCall.engine('model.classify', 'classify', () => $.model.classify(text, labels, options)).pipe(Effect.map((picked) => Option.fromUndefinedOr(picked).pipe(Option.flatMap((hit) => Array.findFirst(labels, (label) => label === hit))))),
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeModel };
