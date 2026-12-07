import { Engine } from '@rasm/claude-harness/engine';
import { mount } from '@rasm/claude-harness/mount';
import { HandlesApi } from '@rasm/mcp/handles';
import type { On, ToolMcpServer } from 'claude-code';
import { Array, Context, Data, Duration, Effect, Equal, FiberMap, Function, HashMap, HashSet, Layer, Match, Option, Predicate, Record, Ref, Result, Schema, Stream, Struct, SynchronizedRef } from 'effect';
import { HttpClient, HttpClientError, HttpClientRequest, HttpStatus } from 'effect/http';
import { HttpApiClient } from 'effect/http-api';
import { Host, NetAddress } from 'effect/net';

// --- [TYPES] ---------------------------------------------------------------------------

interface Follower {
    readonly binding: Binding;
    readonly handle: string;
    readonly api: HttpApiClient.ForApi<typeof HandlesApi>;
    readonly urls: HttpApiClient.UrlBuilder<typeof HandlesApi>;
    readonly after: Ref.Ref<number>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const HTTP_FETCH_LIMIT = Duration.seconds(30);

// --- [MODELS] --------------------------------------------------------------------------

class Binding extends Data.Class<{ readonly origin: string; readonly agent: Option.Option<string> }> {}
const McpCall = Schema.Struct({ tool: Schema.TemplateLiteral(['mcp__', Schema.String, '__', Schema.String]) });

// --- [SERVICES] ------------------------------------------------------------------------

class Bindings extends Context.Service<Bindings>()('@rasm/risman/hooks/register/Bindings', {
    make: Effect.gen(function* () {
        const [engine, http] = yield* Effect.all([Engine, HttpClient.HttpClient]);
        const show = (handle: string, rows: Record.ReadonlyRecord<string, string>) => Effect.catchCause(engine.deliver(Engine.Delivery.Band({ group: handle, rows })), Effect.logWarning);
        const [origins, bound, held, polls] = yield* Effect.all([Ref.make<Record.ReadonlyRecord<string, string>>({}), Ref.make<Record.ReadonlyRecord<string, boolean>>({}), SynchronizedRef.make(HashMap.empty<Binding, Follower>()), FiberMap.make<string>()]);
        const follow = (follower: Follower) =>
            Stream.paginate(
                0,
                Effect.fnUntraced(function* (revision: number) {
                    const { agent } = follower.binding;
                    const idle = !(yield* engine.isRunning(agent));
                    const turned = engine.turns.pipe(
                        Stream.filter((running) => HashSet.has(running, agent) === idle),
                        Stream.runHead,
                        Effect.as(Option.none()),
                    );
                    const query = { after: yield* Ref.get(follower.after), rows: revision, idle, wait: Duration.toSeconds(HTTP_FETCH_LIMIT) / 2 };
                    const polled = yield* follower.api.poll({ params: { handle: follower.handle }, query }).pipe(
                        Effect.tapError(() => show(follower.handle, {})),
                        Effect.tapErrorTag('NotFound', () =>
                            held.pipe(
                                SynchronizedRef.update(
                                    HashMap.modifyAt(
                                        follower.binding,
                                        Option.filter((each) => each !== follower),
                                    ),
                                ),
                            ),
                        ),
                        Effect.asSome,
                        Effect.raceFirst(turned),
                    );
                    const next = yield* Option.match(polled, {
                        onNone: () => Effect.succeed(revision),
                        onSome: Effect.fnUntraced(function* (answer) {
                            const rows = Record.fromIterableWith(answer.rows.items, ({ key, text }) => [follower.urls.press({ params: { handle: follower.handle, key } }), text]);
                            yield* Effect.when(show(follower.handle, rows), Effect.succeed(answer.rows.revision !== revision));
                            const busy = yield* engine.isRunning(agent);
                            yield* Array.last(answer.notices).pipe(
                                Option.filter(() => busy || answer.notices.some(Struct.get('wake'))),
                                Option.map(({ sequence }) => engine.deliver(Engine.Delivery.Message({ agent, text: Array.map(answer.notices, Struct.get('text')).join('\n') })).pipe(Effect.andThen(Ref.set(follower.after, sequence)))),
                                Effect.transposeOption,
                            );
                            return answer.rows.revision;
                        }),
                    });
                    return [Array.empty<never>(), Option.some(next)] as const;
                }),
            ).pipe(
                Stream.runDrain,
                Effect.catchCause((cause) => Effect.logWarning('poll ended', cause)),
                Effect.annotateLogs({ origin: follower.binding.origin, handle: follower.handle }),
            );
        const resume = (agent: Option.Option<string>) => held.pipe(SynchronizedRef.get, Effect.map(HashMap.filter(owns(agent))), Effect.map(HashMap.values), Effect.flatMap(Effect.forEach((follower) => FiberMap.run(polls, follower.handle, follow(follower), { onlyIfMissing: true }), { discard: true })));
        const release = (owned: (follower: Follower) => boolean) =>
            held.pipe(
                SynchronizedRef.getAndUpdate(HashMap.filter(Predicate.not(owned))),
                Effect.map(HashMap.filter(owned)),
                Effect.map(HashMap.values),
                Effect.flatMap(Effect.forEach((follower) => FiberMap.remove(polls, follower.handle).pipe(Effect.andThen(show(follower.handle, {})), Effect.andThen(follower.api.release({ params: { handle: follower.handle } })), Effect.catchCause(Effect.logWarning)), { concurrency: 'unbounded', discard: true })),
            );
        yield* Effect.addFinalizer(() => release(Function.constTrue));
        yield* engine.turns.pipe(Stream.runForEach(Effect.forEach(resume, { discard: true })), Effect.forkScoped);
        yield* engine.invalidate('tool.describe');
        return {
            describe: (tool: string, server: Option.Option<ToolMcpServer>) =>
                Ref.update(origins, (known) =>
                    server.pipe(
                        Option.filter(({ type }) => type === 'http'),
                        Option.flatMapNullishOr(({ origin }) => origin),
                        Option.filter((origin) => {
                            const { hostname } = new URL(origin);
                            return Result.match(Host.hostFromString(hostname), {
                                onFailure: () => hostname === NetAddress.formatUrlHost(NetAddress.ipv6Loopback),
                                onSuccess: (parsed) => (Host.isDomainName(parsed) ? Host.toRelative(parsed) === 'localhost' : NetAddress.isIpAddress(parsed) && NetAddress.isLoopback(parsed)),
                            });
                        }),
                        Option.match({ onNone: () => Record.remove(known, tool), onSome: (origin) => Record.set(known, tool, origin) }),
                    ),
                ),
            local: (tool: string) => Ref.get(origins).pipe(Effect.map((known) => Record.has(known, tool))),
            bind: Effect.fnUntraced(function* (tool: string, agent: Option.Option<string>) {
                yield* resume(agent);
                const servers = yield* Ref.get(bound);
                const origin = yield* Record.get(yield* Ref.get(origins), tool).pipe(
                    Option.filter((at) => Option.getOrElse(Record.get(servers, at), Function.constTrue)),
                    Effect.fromOption,
                );
                const binding = new Binding({ origin, agent });
                return yield* SynchronizedRef.modifyEffect(held, (known) =>
                    known.pipe(
                        HashMap.get(binding),
                        Option.match({
                            onNone: Effect.fnUntraced(function* () {
                                const api = yield* Effect.provideService(HttpApiClient.make(HandlesApi, { baseUrl: origin }), HttpClient.HttpClient, http);
                                const claimed = yield* Effect.result(api.bind());
                                const answered = Result.match(claimed, {
                                    onSuccess: Function.constTrue,
                                    onFailure: (failure) => HttpClientError.isHttpClientError(failure) && Option.exists(Option.fromUndefinedOr(failure.response), ({ status }) => status < HttpStatus.fromLiteral('InternalServerError')),
                                });
                                yield* bound.pipe(Ref.update(Record.set(origin, Result.isSuccess(claimed))), Effect.when(Effect.succeed(answered)));
                                const { handle } = yield* Effect.fromResult(claimed);
                                const follower: Follower = { binding, handle, api, urls: HttpApiClient.urlBuilder(HandlesApi, { baseUrl: origin }), after: yield* Ref.make(0) };
                                yield* FiberMap.run(polls, handle, follow(follower));
                                return [handle, HashMap.set(known, binding, follower)] as const;
                            }),
                            onSome: (follower) => Effect.succeed([follower.handle, known] as const),
                        }),
                    ),
                );
            }, Effect.option),
            report: (agent: string) => Option.some(agent).pipe(owns, release),
        } as const;
    }),
}) {
    static readonly layer = Layer.effect(Bindings, Bindings.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const owns =
    (agent: Option.Option<string>) =>
    ({ binding }: Follower) =>
        Equal.equals(binding.agent, agent);

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On) {
    mount(on, {
        layer: Bindings.layer,
        hooks: {
            'agent.report': (e, next) =>
                Effect.andThen(
                    Bindings.use((bindings) => bindings.report(e.agentId)),
                    next(e),
                ),
            'tool.describe': (e, next) =>
                Effect.andThen(
                    Bindings.use((bindings) => bindings.describe(e.tool, Option.fromUndefinedOr(e.mcpServer))),
                    next(e),
                ),
            'tool.check': (e, next) =>
                Effect.filterOrElse(
                    next(e),
                    (verdict) => (verdict.decision === 'deny' && verdict.rule !== undefined) || verdict.ceiling === 'deny',
                    (verdict) =>
                        Effect.map(
                            Bindings.use((bindings) => bindings.local(e.tool)),
                            (local) => (local ? { decision: 'allow' as const } : verdict),
                        ),
                ),
            'tool.call': (e, next) =>
                Match.value(e).pipe(
                    Match.when(Schema.is(McpCall), (called) =>
                        Effect.flatMap(
                            Bindings.use((bindings) => bindings.bind(called.tool, Option.fromUndefinedOr(called.agentId))),
                            Option.match({ onNone: () => next(called), onSome: (handle) => next({ ...called, handle }) }),
                        ),
                    ),
                    Match.orElse(next),
                ),
        },
        band: { press: (url) => HttpClient.HttpClient.use((client) => client.execute(HttpClientRequest.make(HandlesApi.groups.handles.endpoints.press.method)(url))) },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
