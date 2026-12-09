import { Array, Cause, Context, Effect, HashMap, Option, Predicate, Record, Schema, SchemaAST, type Scope, Stream, Struct, SubscriptionRef, Tuple } from 'effect';
import { McpSchema, McpServer } from 'effect/ai';
import { Server } from '#/server';

// --- [TYPES] ---------------------------------------------------------------------------

type Params<Schemas extends readonly Schema.Constraint[]> = {
    readonly [K in keyof McpServer.ResourceCompletions<Schemas>]: McpServer.ResourceCompletions<Schemas>[K] extends (...args: never) => Effect.Effect<readonly (infer Value)[], infer _E, infer _R> ? Value : never;
};
interface Entry<A> {
    readonly read: Effect.Effect<A, Error>;
    readonly value: A;
}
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

const encodeJsonText = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));
const diffEntries = <A>(last: HashMap.HashMap<string, Entry<A>>, next: HashMap.HashMap<string, Entry<A>>) =>
    Tuple.make(
        next,
        last.pipe(
            HashMap.filter(({ value }, at) => !next.pipe(HashMap.get(at), Option.map(Struct.get('value')), Option.contains(value))),
            HashMap.keys,
            Array.fromIterable,
        ),
    );
const encodeContent = <A>(codec: Schema.Codec<A, Schema.Json>, text: boolean) => {
    const encode = Schema.encodeEffect(codec);
    return Effect.fnUntraced(function* (value: A) {
        const json = yield* encode(value);
        return text && Predicate.isString(json) ? json : yield* encodeJsonText(json);
    }, Effect.orDie);
};
const decodeCompletionContext = <Schemas extends readonly Schema.Codec<unknown, unknown>[]>(decoders: Record.ReadonlyRecord<string, (input: unknown) => Option.Option<unknown>>, context: (typeof McpSchema.Complete.payloadSchema.Type)['context']): Partial<Params<Schemas>> => {
    const empty: Partial<Params<Schemas>> = {};
    const given = context?.arguments ?? {};
    return { ...empty, ...Record.getSomes(Record.map(decoders, (decode, name) => Option.flatMap(Record.get(given, name), decode))) };
};
const track = Effect.fnUntraced(function* <A, R>({ schema, changes, uri, mimeType, description, ...descriptor }: ResourceOptions<A, R> & { readonly uri?: string }) {
    const [server, services, store] = yield* Effect.all([McpServer.McpServer, Effect.context<R>(), SubscriptionRef.make(HashMap.empty<string, Entry<A>>())]);
    const codec = Schema.toCodecJson(schema);
    const text = SchemaAST.isString(SchemaAST.toEncoded(codec.ast));
    const notify = (at: string) => server.notifications['notifications/resources/updated']({ uri: at });
    const provide = <X, E>(effect: Effect.Effect<X, E, R>) => Effect.updateContext(effect, (request: Context.Context<never>) => Context.merge(services, request));
    const record = <E extends Error>(at: string, read: Effect.Effect<A, E>) =>
        read.pipe(
            Effect.tap((value) => SubscriptionRef.update(store, HashMap.set<string, Entry<A>>(at, { read, value }))),
            Effect.tapError((error) => store.pipe(SubscriptionRef.update(HashMap.remove(at)), Effect.when(Effect.succeed(Cause.isNoSuchElementError(error))))),
        );
    yield* changes.pipe(
        Stream.mapEffect(() => SubscriptionRef.get(store)),
        Stream.tap((entries) =>
            Option.fromUndefinedOr(uri).pipe(
                Option.filter((at) => !HashMap.has(entries, at)),
                Option.map(notify),
                Effect.transposeOption,
            ),
        ),
        Stream.flattenIterable,
        Stream.mapEffect(([at, { read }]) => record(at, read).pipe(Effect.catchNoSuchElement, Effect.ignoreCause({ log: 'Error' })), { concurrency: 'unbounded' }),
        Stream.runDrain,
        Effect.forkScoped,
    );
    yield* SubscriptionRef.changes(store).pipe(Stream.mapAccum(HashMap.empty<string, Entry<A>>, diffEntries), Stream.runForEach(notify), Effect.forkScoped);
    const encode = encodeContent(codec, text);
    return {
        descriptor: { ...descriptor, mimeType: text ? mimeType : 'application/json', description: description ?? SchemaAST.resolveDescription(schema.ast) },
        provide,
        read: <E extends Error>(at: string, content: Effect.Effect<A, E, R>) => Effect.filterOrElse(record(at, provide(content)), (value): value is A & Uint8Array => Predicate.isUint8Array(value), encode),
    };
});
const registerStatic = Effect.fnUntraced(function* <A, E extends Error, R>({ schema, content, changes, ...descriptor }: StaticOptions<A, E, R>) {
    const uri = (yield* Server).uri(descriptor.name);
    const tracker = yield* track({ ...descriptor, uri, schema, changes });
    yield* McpServer.registerResource({ ...tracker.descriptor, uri, content: tracker.read(uri, content) });
});
const registerTemplate = <const Schemas extends readonly Schema.Codec<unknown, unknown>[]>(path: TemplateStringsArray, schemas: Schemas) =>
    Effect.fnUntraced(function* <A, E extends Error, R>({ schema, content, changes, completion, ...descriptor }: TemplateOptions<Schemas, A, E, R>) {
        const [server, tracker] = yield* Effect.all([Server, track({ ...descriptor, schema, changes })]);
        const prefixUri = Array.map((part: string, index: number) => (index === 0 ? server.uri(part) : part));
        const decoders = Record.fromEntries(Array.map(schemas, (each, index) => Tuple.make(McpSchema.isParam(each) ? each.name : `param${index}`, Schema.decodeUnknownOption(Schema.toCodecStringTree(each)))));
        yield* McpServer.registerResource(
            Object.assign(prefixUri(path), { raw: prefixUri(path.raw) }),
            ...schemas,
        )({
            ...tracker.descriptor,
            completion: Record.map(
                { ...completion },
                (complete: ((input: string, given: Partial<Params<Schemas>>) => Effect.Effect<Params<Schemas>[keyof Params<Schemas>][], Error, R>) | undefined) => (input: string, context: (typeof McpSchema.Complete.payloadSchema.Type)['context']) =>
                    complete === undefined ? Effect.succeed([]) : tracker.provide(complete(input, decodeCompletionContext<Schemas>(decoders, context))),
            ),
            content: (at, ...params) => tracker.read(at, content(at, ...params)),
        });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

function register<A, E extends Error, R>(options: StaticOptions<A, E, R>): Effect.Effect<void, never, McpServer.McpServer | Server | Scope.Scope | R>;
function register<const Schemas extends readonly Schema.Codec<unknown, unknown>[]>(
    path: TemplateStringsArray,
    ...schemas: Schemas
): <A, E extends Error, R>(options: TemplateOptions<Schemas, A, E, R>) => Effect.Effect<void, never, McpServer.McpServer | Server | Scope.Scope | R | McpServer.ResourceTemplateRequirements<[...Schemas], never, Record<never, never>>>;
function register<A, E extends Error, R, const Schemas extends readonly Schema.Codec<unknown, unknown>[]>(first: StaticOptions<A, E, R> | TemplateStringsArray, ...schemas: Schemas) {
    return 'raw' in first ? registerTemplate(first, schemas) : registerStatic(first);
}
const Resource = { register };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Resource };
