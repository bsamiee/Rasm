import { Array, Cause, Context, Effect, Equal, Function, flow, HashMap, Option, Predicate, Record, Result, Schema, SchemaAST, type Scope, Stream, SubscriptionRef, Tuple } from 'effect';
import { McpSchema, McpServer } from 'effect/ai';
import { Server } from '#/server';

// --- [TYPES] ---------------------------------------------------------------------------

type Params<Schemas extends readonly Schema.Constraint[]> = {
    readonly [K in keyof McpServer.ResourceCompletions<Schemas>]: McpServer.ResourceCompletions<Schemas>[K] extends (...args: never) => Effect.Effect<readonly (infer Value)[], unknown, unknown> ? Value : never;
};
type ResourceOptions<A, R> = Omit<typeof McpServer.registerResource extends { (options: infer Options): unknown; (...template: never): unknown } ? Options : never, 'uri' | 'content'> & {
    readonly schema: Schema.Codec<A, unknown>;
    readonly changes: Stream.Stream<unknown, never, R>;
};
type StaticOptions<A, E extends Error, R> = ResourceOptions<A, R> & {
    readonly content: Effect.Effect<A, E, R>;
};
type TemplateOptions<Schemas extends readonly Schema.Codec<unknown, unknown>[], A, E extends Error, R> = ResourceOptions<A, R> & {
    readonly completion?: { readonly [K in keyof Params<Schemas>]?: (input: string, given: Partial<Params<Schemas>>) => Effect.Effect<Params<Schemas>[K][], Error, R> } | undefined;
    readonly content: (uri: string, ...params: { readonly [K in keyof Schemas]: Schemas[K]['Type'] }) => Effect.Effect<A, E, R>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const track = Effect.fnUntraced(function* <A, R>({ schema, changes, uri, ...descriptor }: ResourceOptions<A, R> & { readonly uri?: string }) {
    const unread = HashMap.empty<string, { readonly read: Effect.Effect<A, Error>; readonly value: A }>();
    const [server, services, store] = yield* Effect.all([McpServer.McpServer, Effect.context<R>(), SubscriptionRef.make(unread)]);
    const body = schema.pipe(
        Schema.toCodecJson,
        Result.liftPredicate((json: Schema.Codec<A, Schema.Json>): json is Schema.Codec<A, string> => SchemaAST.isString(SchemaAST.toEncoded(json.ast)), Schema.fromJsonString),
        Result.match({ onFailure: (codec) => ({ codec, mimeType: 'application/json' }), onSuccess: (codec) => ({ codec, mimeType: descriptor.mimeType }) }),
    );
    const encode = flow(Schema.encodeEffect(body.codec), Effect.orDie);
    const notify = (at: string) => server.notifications['notifications/resources/updated']({ uri: at });
    const provide = <X, E>(effect: Effect.Effect<X, E, R>) => Effect.updateContext(effect, (request: Context.Context<never>) => Context.merge(services, request));
    const record = <E extends Error>(at: string, read: Effect.Effect<A, E>) =>
        read.pipe(
            Effect.tap((value) => SubscriptionRef.update(store, (entries) => HashMap.set(entries, at, { read, value }))),
            Effect.tapError((error) => (Cause.isNoSuchElementError(error) ? store.pipe(SubscriptionRef.update(HashMap.remove(at))) : Effect.void)),
        );
    yield* changes.pipe(
        Stream.mapEffect(() => SubscriptionRef.get(store)),
        Stream.tap((entries) =>
            Effect.forEach(
                Array.fromNullishOr(uri).filter((at) => !HashMap.has(entries, at)),
                notify,
                { discard: true },
            ),
        ),
        Stream.flattenIterable,
        Stream.mapEffect(([at, { read }]) => record(at, read).pipe(Effect.catchNoSuchElement, Effect.ignoreCause({ log: 'Error' })), { concurrency: 'unbounded' }),
        Stream.runDrain,
        Effect.forkScoped,
    );
    yield* SubscriptionRef.changes(store).pipe(
        Stream.mapAccum(
            () => unread,
            (last, next) => [next, HashMap.toEntries(last).flatMap(([at, { value }]) => (HashMap.get(next, at).pipe(Option.exists((held) => Equal.equals(held.value, value))) ? [] : [at]))],
        ),
        Stream.runForEach(notify),
        Effect.forkScoped,
    );
    return {
        descriptor: { ...descriptor, mimeType: body.mimeType, description: descriptor.description ?? SchemaAST.resolveDescription(schema.ast) },
        provide,
        read: <E extends Error>(at: string, content: Effect.Effect<A, E, R>) => Effect.filterOrElse(record(at, provide(content)), (value): value is A & Uint8Array => Predicate.isUint8Array(value), encode),
    };
});
const registerStatic = Effect.fnUntraced(function* <A, E extends Error, R>({ content, ...options }: StaticOptions<A, E, R>) {
    const uri = (yield* Server).uri(options.name);
    const { descriptor, read } = yield* track({ ...options, uri });
    yield* McpServer.registerResource({ ...descriptor, uri, content: read(uri, content) });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

function register<A, E extends Error, R>(options: StaticOptions<A, E, R>): Effect.Effect<void, never, McpServer.McpServer | Server | Scope.Scope | R>;
function register<const Schemas extends readonly Schema.Codec<unknown, unknown>[]>(
    path: TemplateStringsArray,
    ...schemas: Schemas
): <A, E extends Error, R>(options: TemplateOptions<Schemas, A, E, R>) => Effect.Effect<void, never, McpServer.McpServer | Server | Scope.Scope | R | McpServer.ResourceTemplateRequirements<[...Schemas], never, Record<never, never>>>;
function register<A, E extends Error, R, const Schemas extends readonly Schema.Codec<unknown, unknown>[]>(first: StaticOptions<A, E, R> | TemplateStringsArray, ...schemas: Schemas) {
    return 'raw' in first
        ? Effect.fnUntraced(function* <Value, Failure extends Error, Services>({ content, completion, ...options }: TemplateOptions<Schemas, Value, Failure, Services>) {
              const [server, { descriptor, provide, read }] = yield* Effect.all([Server, track(options)]);
              const prefixUri = ([head = '', ...tail]: readonly string[]) => [server.uri(head), ...tail];
              const empty: Partial<Params<Schemas>> = {};
              const decodeGiven = Schema.decodeUnknownEffect(
                  Schema.Struct(Record.fromEntries(Array.map(schemas, (each: Schema.Codec<unknown, unknown>, index) => Tuple.make(McpSchema.isParam(each) ? each.name : `param${index}`, each.pipe(Schema.toCodecStringTree, Schema.optionalKey, Schema.catchDecoding(Function.constant(Effect.succeedNone))))))),
              );
              yield* McpServer.registerResource(
                  Object.assign(prefixUri(first), { raw: prefixUri(first.raw) }),
                  ...schemas,
              )({
                  ...descriptor,
                  completion: Record.map(
                      { ...completion },
                      (complete: NonNullable<TemplateOptions<Schemas, Value, Failure, Services>['completion']>[keyof Params<Schemas>]) => (input: string, context: (typeof McpSchema.Complete.payloadSchema.Type)['context']) =>
                          decodeGiven(context?.arguments ?? {}).pipe(
                              Effect.flatMap((given) => complete?.(input, { ...empty, ...given }) ?? Effect.succeed([])),
                              provide,
                          ),
                  ),
                  content: (at, ...params) => read(at, content(at, ...params)),
              });
          })
        : registerStatic(first);
}
const Resource = { register };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Resource };
