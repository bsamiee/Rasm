import { Array, Cause, Context, Effect, Equal, Function, flow, HashMap, Layer, Option, Predicate, Record, Ref, Result, Schema, SchemaAST, Stream, Tuple } from 'effect';
import { McpSchema, McpServer } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type Params<Schemas extends readonly Schema.Constraint[]> = {
    readonly [K in keyof McpServer.ResourceCompletions<Schemas>]: McpServer.ResourceCompletions<Schemas>[K] extends (...args: never) => Effect.Effect<readonly (infer Value)[], unknown, unknown> ? Value : never;
};
type ResourceOptions<A, R> = Omit<typeof McpServer.registerResource extends { (options: infer Options): unknown; (...template: never): unknown } ? Options : never, 'uri' | 'content'> & { readonly schema: Schema.Codec<A, unknown>; readonly changes?: Stream.Stream<unknown, never, R> | undefined };
type StaticOptions<A, E extends Error, R> = ResourceOptions<A, R> & { readonly content: Effect.Effect<A, E, R> };
type TemplateOptions<Schemas extends readonly Schema.Codec<unknown, unknown>[], A, E extends Error, R> = ResourceOptions<A, R> & {
    readonly completion?: { readonly [K in keyof Params<Schemas>]?: (input: string, given: Partial<Params<Schemas>>) => Effect.Effect<readonly Params<Schemas>[K][], Error, R> } | undefined;
    readonly content: (uri: string, ...params: { readonly [K in keyof Schemas]: Schemas[K]['Type'] }) => Effect.Effect<A, E, R>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const track = Effect.fnUntraced(function* <A, R>({ schema, changes = Stream.empty, uri, ...descriptor }: ResourceOptions<A, R> & { readonly uri?: string }) {
    const [server, services, store] = yield* Effect.all([McpServer.McpServer, Effect.context<R>(), Ref.make(HashMap.empty<string, { readonly read: Effect.Effect<A, Error>; readonly value: A }>())]);
    const body = schema.pipe(
        Schema.toCodecJson,
        Result.liftPredicate((json: Schema.Codec<A, Schema.Json>): json is Schema.Codec<A, string> => SchemaAST.isString(SchemaAST.toEncoded(json.ast)), Schema.fromJsonString),
        Result.match({ onFailure: (codec) => ({ codec, mimeType: descriptor.mimeType ?? 'application/json' }), onSuccess: (codec) => ({ codec, mimeType: descriptor.mimeType }) }),
    );
    const encode = flow(Schema.encodeEffect(body.codec), Effect.orDie);
    const notify = (at: string) => server.notifications['notifications/resources/updated']({ uri: at });
    const provide = <X, E>(effect: Effect.Effect<X, E, R>) => Effect.updateContext(effect, (request: Context.Context<never>) => Context.merge(services, request));
    const settle = (at: string, next: Option.Option<{ readonly read: Effect.Effect<A, Error>; readonly value: A }>) =>
        Ref.modify(store, (entries) => [HashMap.get(entries, at).pipe(Option.exists((held) => !Option.exists(next, ({ value }) => Equal.equals(held.value, value)))), Option.match(next, { onNone: () => HashMap.remove(entries, at), onSome: (entry) => HashMap.set(entries, at, entry) })]).pipe(
            Effect.flatMap((changed) => (changed ? notify(at) : Effect.void)),
        );
    const record = <E extends Error>(at: string, read: Effect.Effect<A, E>) =>
        read.pipe(
            Effect.tap((value) => settle(at, Option.some({ read, value }))),
            Effect.tapError((error) => (Cause.isNoSuchElementError(error) ? settle(at, Option.none()) : Effect.void)),
        );
    yield* changes.pipe(
        Stream.mapEffect(() => Ref.get(store)),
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
    return {
        descriptor: { ...descriptor, mimeType: body.mimeType, description: descriptor.description ?? SchemaAST.resolveDescription(schema.ast) },
        provide,
        read: <E extends Error>(at: string, content: Effect.Effect<A, E, R>) => Effect.filterOrElse(record(at, provide(content)), (value): value is A & Uint8Array => Predicate.isUint8Array(value), encode),
    };
});

const makeResource = <Self>(
    serverUri: Effect.Effect<(path: string) => string, never, Self>,
): {
    <A, E extends Error, R>(options: StaticOptions<A, E, R>): Layer.Layer<never, never, McpServer.McpServer | Self | R>;
    <const Schemas extends readonly Schema.Codec<unknown, unknown>[]>(
        path: TemplateStringsArray,
        ...schemas: Schemas
    ): <A, E extends Error, R>(options: TemplateOptions<Schemas, A, E, R>) => Layer.Layer<never, never, McpServer.McpServer | Self | R | McpServer.ResourceTemplateRequirements<[...Schemas], never, Record<never, never>>>;
} => {
    function resource<A, E extends Error, R>(options: StaticOptions<A, E, R>): Layer.Layer<never, never, McpServer.McpServer | Self | R>;
    function resource<const Schemas extends readonly Schema.Codec<unknown, unknown>[]>(
        path: TemplateStringsArray,
        ...schemas: Schemas
    ): <A, E extends Error, R>(options: TemplateOptions<Schemas, A, E, R>) => Layer.Layer<never, never, McpServer.McpServer | Self | R | McpServer.ResourceTemplateRequirements<[...Schemas], never, Record<never, never>>>;
    function resource<A, E extends Error, R, const Schemas extends readonly Schema.Codec<unknown, unknown>[]>(first: StaticOptions<A, E, R> | TemplateStringsArray, ...schemas: Schemas) {
        return 'raw' in first
            ? <Value, Failure extends Error, Services>({ content, completion, ...options }: TemplateOptions<Schemas, Value, Failure, Services>) =>
                  Effect.gen(function* () {
                      const [uri, { descriptor, provide, read }] = yield* Effect.all([serverUri, track(options)]);
                      const prefixUri = ([head = '', ...tail]: readonly string[]) => [uri(head), ...tail];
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
                  }).pipe(Layer.effectDiscard)
            : Effect.gen(function* () {
                  const { content, ...options } = first;
                  const uri = (yield* serverUri)(options.name);
                  const { descriptor, read } = yield* track({ ...options, uri });
                  yield* McpServer.registerResource({ ...descriptor, uri, content: read(uri, content) });
              }).pipe(Layer.effectDiscard);
    }
    return resource;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeResource };
