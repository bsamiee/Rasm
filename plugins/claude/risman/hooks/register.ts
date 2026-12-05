import { Engine } from '@rasm/claude-code/engine';
import { host } from '@rasm/claude-code/mod';
import { HandlesApi } from '@rasm/mcp/handles';
import type { On, ToolMcpServer } from 'claude-code';
import { Array, Context, Data, Duration, Effect, Equal, FiberMap, Function, HashMap, HashSet, Layer, Option, type PlatformError, Record, Ref, Result, Stream, Struct, SynchronizedRef } from 'effect';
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

// --- [SERVICES] ------------------------------------------------------------------------

class Bindings extends Context.Service<
    Bindings,
    {
        readonly describe: (tool: string, server: Option.Option<ToolMcpServer>) => Effect.Effect<void>;
        readonly local: (tool: string) => Effect.Effect<boolean>;
        readonly bind: (tool: string, agent: Option.Option<string>) => Effect.Effect<Option.Option<string>>;
        readonly report: (agent: string) => Effect.Effect<void>;
    }
>()('@rasm/risman/hooks/register/Bindings') {
    static readonly layer = Layer.effect(
        Bindings,
        Effect.gen(function* () {
            const [engine, http] = yield* Effect.all([Engine, HttpClient.HttpClient]);
            const show = (handle: string, rows: Record.ReadonlyRecord<string, string>) => Effect.catchCause(engine.deliver(Engine.Delivery.Band({ group: handle, rows })), Effect.logWarning);
            const forget = (follower: Follower) => SynchronizedRef.update(held, (known) => (Option.exists(HashMap.get(known, follower.binding), (kept) => kept === follower) ? HashMap.remove(known, follower.binding) : known));
            const [origins, bound, held, polls] = yield* Effect.all([Ref.make<Record.ReadonlyRecord<string, string>>({}), Ref.make<Record.ReadonlyRecord<string, boolean>>({}), SynchronizedRef.make(HashMap.empty<Binding, Follower>()), FiberMap.make<string>()]);
            const deliver = Effect.fnUntraced(function* (follower: Follower, revision: number, polled: typeof HandlesApi.PollResult.Type) {
                const rows = Record.fromIterableWith(polled.rows.items, ({ key, text }) => [follower.urls.press({ params: { handle: follower.handle, key } }), text]);
                yield* Effect.when(show(follower.handle, rows), Effect.succeed(polled.rows.revision !== revision));
                const idle = !(yield* engine.isRunning(follower.binding.agent));
                yield* Array.last(polled.notices).pipe(
                    Option.filter(() => !idle || polled.notices.some(Struct.get('wake'))),
                    Option.match({
                        onNone: () => Effect.void,
                        onSome: ({ sequence }) => engine.deliver(Engine.Delivery.Message({ agent: follower.binding.agent, text: Array.map(polled.notices, Struct.get('text')).join('\n') })).pipe(Effect.andThen(Ref.set(follower.after, sequence))),
                    }),
                );
                return polled.rows.revision;
            });
            const round = Effect.fnUntraced(function* (follower: Follower, revision: number) {
                const { agent } = follower.binding;
                const idle = !(yield* engine.isRunning(agent));
                const turned = engine.turns.pipe(
                    Stream.filter((running) => HashSet.has(running, agent) === idle),
                    Stream.runHead,
                    Effect.as(Option.none<typeof HandlesApi.PollResult.Type>()),
                );
                const query = { after: yield* Ref.get(follower.after), rows: revision, idle, wait: Duration.toSeconds(HTTP_FETCH_LIMIT) / 2 };
                const polled = yield* follower.api.poll({ params: { handle: follower.handle }, query }).pipe(
                    Effect.tapError(() => show(follower.handle, {})),
                    Effect.tapErrorTag('NotFound', () => forget(follower)),
                    Effect.asSome,
                    Effect.raceFirst(turned),
                );
                const next = yield* Option.match(polled, { onNone: () => Effect.succeed(revision), onSome: (answer) => deliver(follower, revision, answer) });
                return [Array.empty<never>(), Option.some(next)] as const;
            });
            const follow = (follower: Follower) =>
                Stream.paginate(0, (revision: number) => round(follower, revision)).pipe(
                    Stream.runDrain,
                    Effect.catchCause((cause) => Effect.logWarning('poll ended', cause)),
                    Effect.annotateLogs({ origin: follower.binding.origin, handle: follower.handle }),
                );
            const bind = Effect.fnUntraced(function* (binding: Binding, bindings: HashMap.HashMap<Binding, Follower>) {
                const api = yield* Effect.provideService(HttpApiClient.make(HandlesApi, { baseUrl: binding.origin }), HttpClient.HttpClient, http);
                const claimed = yield* Effect.result(api.bind());
                const answered = Result.match(claimed, {
                    onSuccess: Function.constTrue,
                    onFailure: (failure) => HttpClientError.isHttpClientError(failure) && Option.exists(Option.fromUndefinedOr(failure.response), ({ status }) => status < HttpStatus.fromLiteral('InternalServerError')),
                });
                yield* Effect.when(Ref.update(bound, Record.set(binding.origin, Result.isSuccess(claimed))), Effect.succeed(answered));
                const { handle } = yield* Effect.fromResult(claimed);
                const follower: Follower = { binding, handle, api, urls: HttpApiClient.urlBuilder(HandlesApi, { baseUrl: binding.origin }), after: yield* Ref.make(0) };
                yield* FiberMap.run(polls, handle, follow(follower));
                return [handle, HashMap.set(bindings, binding, follower)] as const;
            });
            const resume = (agent: Option.Option<string>) => SynchronizedRef.get(held).pipe(Effect.flatMap((known) => Effect.forEach(HashMap.values(HashMap.filter(known, owns(agent))), (follower) => FiberMap.run(polls, follower.handle, follow(follower), { onlyIfMissing: true }), { discard: true })));
            const release = (owned: (follower: Follower) => boolean) =>
                SynchronizedRef.getAndUpdate(held, (known) => HashMap.filter(known, (follower) => !owned(follower))).pipe(
                    Effect.flatMap((known) =>
                        Effect.forEach(HashMap.values(HashMap.filter(known, owned)), (follower) => FiberMap.remove(polls, follower.handle).pipe(Effect.andThen(show(follower.handle, {})), Effect.andThen(follower.api.release({ params: { handle: follower.handle } })), Effect.catchCause(Effect.logWarning)), {
                            concurrency: 'unbounded',
                            discard: true,
                        }),
                    ),
                );
            yield* Effect.addFinalizer(() => release(Function.constTrue));
            yield* Effect.forkScoped(Stream.runForEach(engine.turns, (running) => Effect.forEach(running, resume, { discard: true })));
            yield* engine.invalidate('tool.describe');
            return {
                describe: (tool, server) => Ref.update(origins, (known) => server.pipe(Option.flatMap(loopback), Option.match({ onNone: () => Record.remove(known, tool), onSome: (origin) => Record.set(known, tool, origin) }))),
                local: (tool) => Ref.get(origins).pipe(Effect.map((known) => Record.has(known, tool))),
                bind: Effect.fnUntraced(function* (tool: string, agent: Option.Option<string>) {
                    yield* resume(agent);
                    const servers = yield* Ref.get(bound);
                    const origin = yield* Effect.fromOption(Option.filter(Record.get(yield* Ref.get(origins), tool), (at) => Option.getOrElse(Record.get(servers, at), Function.constTrue)));
                    const binding = new Binding({ origin, agent });
                    return yield* SynchronizedRef.modifyEffect(held, (known) =>
                        Option.match(HashMap.get(known, binding), {
                            onNone: () => bind(binding, known),
                            onSome: (follower) => Effect.succeed([follower.handle, known] as const),
                        }),
                    );
                }, Effect.option),
                report: (agent) => Option.some(agent).pipe(owns, release),
            };
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const loopback = ({ type, origin }: ToolMcpServer) =>
    Option.filter(Option.fromUndefinedOr(origin), (at) => {
        const { hostname } = new URL(at);
        return (
            type === 'http' &&
            Result.match(Host.hostFromString(hostname), {
                onFailure: () => hostname === NetAddress.formatUrlHost(NetAddress.ipv6Loopback),
                onSuccess: (parsed) => (Host.isDomainName(parsed) ? Host.toRelative(parsed) === 'localhost' : NetAddress.isIpAddress(parsed) && NetAddress.isLoopback(parsed)),
            })
        );
    });
const owns =
    (agent: Option.Option<string>) =>
    ({ binding }: Follower) =>
        Equal.equals(binding.agent, agent);

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On) {
    host<Bindings, never, PlatformError.PlatformError | HttpClientError.HttpClientError>(on, {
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
                Effect.flatMap(
                    Bindings.use((bindings) => bindings.bind(e.tool, Option.fromUndefinedOr(e.agentId))),
                    Option.match({ onNone: () => next(e), onSome: (handle) => next({ ...e, handle }) }),
                ),
        },
        band: { press: (url) => HttpClient.HttpClient.use((client) => client.execute(HttpClientRequest.make(HandlesApi.groups.handles.endpoints.press.method)(url))) },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
