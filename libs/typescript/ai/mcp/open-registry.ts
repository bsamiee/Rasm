import { ATTR_RPC_METHOD } from '@opentelemetry/semantic-conventions';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Boolean, Cause, Context, Deferred, Effect, Fiber, Function, Layer, Option, Record, Ref, Schema, Stream, Struct, TxSubscriptionRef, UndefinedOr } from 'effect';
import { McpSchema, McpServer } from 'effect/ai';
import { Annotations } from '#/annotations';
import { HandleState } from '#/handle-state';
import { openServerState } from '#/open-server-state';
import { runToolCall } from '#/run-tool-call';

// --- [VALUES] --------------------------------------------------------------------------

const methods = { tools: McpSchema.CallTool._tag, resources: McpSchema.ReadResource._tag, prompts: McpSchema.GetPrompt._tag } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type State = Effect.Success<ReturnType<typeof openServerState>>;

const ServerFields = Schema.Struct({
    handle: Schema.optionalKey(Schema.String),
    droppedNotices: Schema.optionalKey(Schema.Natural),
    notices: Schema.optionalKey(Schema.Array(Schema.Json)),
    early: Schema.optionalKey(Schema.Struct({ ...HandleState.Running.fields, reason: Schema.optionalKey(Schema.Json) })),
    running: Schema.optionalKey(Schema.Array(HandleState.Running)),
});

const serverProperties = Record.map(ServerFields.fields, (field) => Schema.toJsonSchemaDocument(field, { onExcessProperty: 'error' }).schema);

// --- [OPERATIONS] ----------------------------------------------------------------------

const answerError = ({ message }: { readonly message: string }) => Effect.succeed(McpSchema.CallToolResult.make({ isError: true, content: [McpSchema.TextContent.make({ text: message })] }));
const isToolJson = Schema.is(McpSchema.ToolJson);
const rankValues = SearchMatcher.default.rank({ fields: { value: { value: Function.identity<string> } } });

const rankCompletions =
    <C, R>(complete: (input: string, context: C) => Effect.Effect<McpSchema.CompleteResult, McpSchema.InternalError, R>) =>
    (input: string, context: C) =>
        Effect.map(complete(input, context), ({ completion: { values }, ...rest }) => {
            const ordered = rankValues(values, input).map(Struct.get('item'));
            return McpSchema.CompleteResult.make({ ...rest, completion: { values: ordered, total: ordered.length } });
        });

const visibilityServices = ({ visibility, scope }: State, { kind, key }: { readonly kind: keyof typeof methods; readonly key: string }, { annotations, services = Context.empty() }: Pick<Parameters<McpServer.McpServer['Service']['addResource']>[0], 'annotations' | 'services'>) =>
    UndefinedOr.match(Context.getOrUndefined(annotations, Annotations.Visibility), {
        onUndefined: () => Effect.succeed(services),
        onDefined: (visible) => {
            const checked = visible.pipe(
                Effect.tapCause((cause) => Effect.annotateLogs(Effect.logError('visibility check failed', cause), { [ATTR_RPC_METHOD]: methods[kind], target: key })),
                Effect.mapError(({ message }) => McpSchema.InternalError.make({ message })),
            );
            return checked.pipe(
                Effect.flatMap((visibleNow) => Ref.update(visibility, (current) => ({ ...current, [kind]: { ...current[kind], [key]: visibleNow } }))),
                Effect.ignore,
                Effect.andThen(Layer.buildWithScope(McpServer.visibility(() => checked).layer, scope)),
                Effect.map((middleware) => Context.merge(services, middleware)),
            );
        },
    });

const reservedNames = ({ properties }: State, { inputSchema, outputSchema }: McpSchema.Tool) => [...Array.intersection(Record.keys(properties), Record.keys(inputSchema.properties ?? {})), ...Array.intersection(Record.keys(serverProperties), isToolJson(outputSchema) ? Record.keys(outputSchema.properties ?? {}) : [])];

const exposeTool = ({ properties }: State, tool: McpSchema.Tool, annotations: Context.Context<never> = Context.empty()) => {
    const { outputSchema } = tool;
    const meta = { ...Annotations.meta(annotations), ...tool._meta };
    return McpSchema.Tool.make({
        ...tool,
        ...(!Record.isEmptyReadonlyRecord(meta) && { _meta: meta }),
        inputSchema: { ...tool.inputSchema, properties: { ...tool.inputSchema.properties, ...properties } },
        ...(isToolJson(outputSchema) && {
            outputSchema: {
                ...Struct.omit(outputSchema, ['required']),
                properties: { ...serverProperties, ...outputSchema.properties },
                ...(Array.isReadonlyArrayNonEmpty(outputSchema.required ?? []) && { anyOf: [{ required: outputSchema.required }, { required: ['early'] satisfies (keyof typeof ServerFields.fields)[] }] }),
            },
        }),
    });
};

const wrapServer = (state: State) =>
    McpServer.McpServer.of({
        ...state.server,
        addTool: (options) => {
            const { name } = options.tool;
            const reserved = reservedNames(state, options.tool);
            return Array.isArrayNonEmpty(reserved)
                ? Effect.die(new Cause.IllegalArgumentError(`tool ${name}: ${reserved.join(', ')} belongs to the server, which adds it to every tool`))
                : Effect.flatMap(visibilityServices(state, { kind: 'tools', key: name }, options), (services) =>
                      state.server.addTool({
                          ...options,
                          services,
                          tool: exposeTool(state, options.tool, options.annotations),
                          handle: (payload: Record.ReadonlyRecord<string, unknown>) => runToolCall(state, { tool: name, payload, invoke: (args) => Effect.catchTag(options.handle(args), 'InvalidParams', answerError) }),
                      }),
                  );
        },
        addToolSource: (options) =>
            state.server.addToolSource({
                ...options,
                list: Effect.flatMap(
                    options.list,
                    Effect.forEach((tool) => {
                        const reserved = reservedNames(state, tool);
                        return Array.isArrayNonEmpty(reserved) ? Effect.logError(`tool left out, the server adds ${reserved.join(', ')} to every tool`).pipe(Effect.annotateLogs({ [ATTR_RPC_METHOD]: methods.tools, target: tool.name }), Effect.as([])) : Effect.succeed([exposeTool(state, tool)]);
                    }),
                ).pipe(Effect.map(Array.flatten)),
                call: (name, payload) => runToolCall(state, { tool: name, payload, invoke: (args) => Effect.catchTags(options.call(name, args), { InvalidParams: answerError, InternalError: answerError }) }),
            }),
        addResource: (options) => Effect.flatMap(visibilityServices(state, { kind: 'resources', key: options.resource.uri }, options), (services) => state.server.addResource({ ...options, services })),
        addResourceTemplate: (options) => Effect.flatMap(visibilityServices(state, { kind: 'resources', key: options.template.uriTemplate }, options), (services) => state.server.addResourceTemplate({ ...options, services, completions: Record.map(options.completions, rankCompletions) })),
        addPrompt: (options) => Effect.flatMap(visibilityServices(state, { kind: 'prompts', key: options.prompt.name }, options), (services) => state.server.addPrompt({ ...options, services, completions: Record.map(options.completions, rankCompletions) })),
    });

const openRegistry = Effect.fnUntraced(function* ({ instructions, ...options }: Parameters<typeof openServerState>[0] & McpSchema.Implementation & { readonly instructions?: string | undefined }) {
    const state = yield* openServerState(options);
    const { server, live, limit, nextSequence, persisted, visibility } = state;
    const states = Effect.flatMap(TxSubscriptionRef.get(live), (refs) => Effect.all(Record.map(refs, TxSubscriptionRef.get)));
    const readVisibility = Effect.suspend(() =>
        Effect.all({
            tools: Effect.all(Record.fromIterableWith(server.tools, ({ tool, annotations }) => [tool.name, Context.get(annotations, Annotations.Visibility)])),
            resources: Effect.all({
                ...Record.fromIterableWith(server.resources, ({ resource, annotations }) => [resource.uri, Context.get(annotations, Annotations.Visibility)]),
                ...Record.fromIterableWith(server.resourceTemplates, ({ template, annotations }) => [template.uriTemplate, Context.get(annotations, Annotations.Visibility)]),
            }),
            prompts: Effect.all(Record.fromIterableWith(server.prompts, ({ prompt, annotations }) => [prompt.name, Context.get(annotations, Annotations.Visibility)])),
        }),
    );
    const service = {
        implementation: McpSchema.Implementation.make(Struct.pick(options, Struct.keys(McpSchema.Implementation.fields))),
        uri: (path: string) => `${state.scheme}://${path}`,
        instructions: Effect.suspend(() => Effect.filter([...server.tools, ...server.resources, ...server.resourceTemplates, ...server.prompts], ({ annotations }) => Effect.orElseSucceed(Context.get(annotations, Annotations.Visibility), () => false))).pipe(
            Effect.map((visible) => Array.dedupe([...Array.fromNullishOr(instructions), ...visible.flatMap(({ annotations }) => Context.get(annotations, Annotations.Instructions))]).join('\n')),
        ),
        draining: Deferred.await(state.draining),
        states: <A>(reference: Context.Reference<A>): Stream.Stream<readonly A[]> =>
            TxSubscriptionRef.changesStream(live).pipe(
                Stream.switchMap((refs) => Array.match(Record.values(refs), { onEmpty: () => Stream.make(Array.empty<HandleState>()), onNonEmpty: (stateRefs) => Stream.zipLatestAll(...Array.map(stateRefs, TxSubscriptionRef.changesStream)) })),
                Stream.map(Array.map(({ values }) => Context.get(values, reference))),
            ),
        deliver: <A>(events: Stream.Stream<A>, route: (event: A, state: Context.Context<never>) => Parameters<HandleState['deliver']>[0]) =>
            Stream.runForEach(events, (event) =>
                Effect.gen(function* () {
                    const [sequence, refs] = yield* Effect.all([nextSequence, TxSubscriptionRef.get(live)]);
                    const step = (handleState: HandleState) => handleState.deliver(route(event, handleState.values), { sequence, limit });
                    yield* Effect.forEach(Record.values(refs), (ref) => TxSubscriptionRef.update(ref, (handleState) => (handleState.inProgress > 0 ? handleState.with({ deferred: [...handleState.deferred, step] }) : step(handleState))), { discard: true });
                }).pipe(Effect.tx),
            ).pipe(Effect.forkScoped, Effect.asVoid),
        persist: Effect.fnUntraced(function* <A, RD, RE>(reference: Context.Reference<A>, schema: Schema.Codec<A, unknown, RD, RE>) {
            const { key } = reference;
            const codec = Schema.toCodecJson(schema);
            const decode = Schema.decodeEffect(codec);
            const encode = Schema.encodeEffect(codec);
            const [context, refs] = yield* Effect.all([Effect.context<RD | RE>(), TxSubscriptionRef.get(live)]);
            yield* Ref.update(
                persisted,
                Record.set(key, (values: Context.Context<never>) => values.pipe(Context.get(reference), encode, Effect.provideContext(context), Effect.orDie)),
            );
            const restore = Effect.fnUntraced(function* (ref: TxSubscriptionRef.TxSubscriptionRef<HandleState>, json: Schema.Json) {
                const value = yield* decode(json).pipe(
                    Effect.provideContext(context),
                    Effect.tapError((error) => Effect.logWarning('stored value unreadable, default kept', Cause.fail(error)).pipe(Effect.annotateLogs({ key }))),
                    Effect.option,
                );
                yield* TxSubscriptionRef.update(ref, (handleState) => handleState.with({ undecoded: Record.remove(handleState.undecoded, key), values: Option.match(value, { onNone: () => handleState.values, onSome: (stored) => Context.add(handleState.values, reference, stored) }) }));
            });
            yield* Effect.forEach(Record.values(refs), (ref) => Effect.flatMap(TxSubscriptionRef.get(ref), ({ undecoded }) => Option.match(Record.get(undecoded, key), { onNone: () => Effect.void, onSome: (json) => restore(ref, json) })), { concurrency: 'unbounded', discard: true });
        }),
        notifyListChanged: Effect.gen(function* () {
            const now = yield* readVisibility;
            const before = yield* Ref.getAndSet(visibility, now);
            yield* Effect.forEach(
                Record.keys(now).filter((kind) => Record.some(Record.intersection(now[kind], before[kind], Boolean.xor), Function.identity)),
                (kind) => server.notifications[`notifications/${kind}/list_changed`]({}),
                { discard: true },
            );
        }),
    };
    return {
        service,
        server: wrapServer(state),
        drain: Deferred.succeed(state.draining, undefined).pipe(
            Effect.andThen(states),
            Effect.flatMap((handleStates) => Fiber.interruptAll(Record.values(handleStates).flatMap(({ running }) => running.map(Struct.get('fiber'))))),
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openRegistry };
