import { Host } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Context, Effect, Equal, Fiber, Function, HashMap, HashSet, Layer, Number, Option, Predicate, PubSub, RcMap, Record, Result, Schema, Semaphore, Stream, Struct } from 'effect';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { TargetState } from '#/target-state';

// --- [TYPES] ---------------------------------------------------------------------------

type Id = Instance['instance'];
type Application = typeof ApplicationCatalog.Application.Type;

const { Current, InstanceLease } = TargetState;

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEnd = Schema.encodeEffect(Schema.toCodecJson(Schema.Struct({ application: Schema.String, container: Schema.optionalKey(InstanceEvent.fields.change.cases.prompting.fields.container), state: Schema.optionalKey(Instance.State) })));
const isWatched = Schema.is(Instance.Watched);
const isInterrupting = Instance.State.matchOrElse({ running: ({ status, windows }) => windows.some(Struct.get('prompting')) || status._tag === 'unresponsive', failed: Function.constFalse }, Function.constTrue);
const hasPresence = Instance.State.matchOrElse({ running: ({ windows, statusItems }) => windows.some(Struct.get('presented')) || Option.exists(Option.flatMap(Option.fromUndefinedOr(statusItems), Result.getSuccess), Number.isGreaterThan(0)) }, Function.constFalse);

const current = Handle.use((handle) => handle.get(Current));
const change = (step: (state: TargetState) => TargetState) => Handle.use((handle) => handle.update(Current, step));

const endOf = (application: string, seen: Option.Option<Instance>, prompt?: Pick<Extract<InstanceEvent['change'], { readonly _tag: 'prompting' }>, 'container'>) => Effect.orDie(encodeEnd({ application, ...prompt, ...seen.pipe(Option.map(Struct.pick(['state'])), Option.getOrUndefined) }));

// --- [LISTING]

const followInstances = Effect.gen(function* () {
    const [client, catalog, server] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server]);
    const bundles = yield* catalog.byBundle;
    yield* server.deliver(
        client.instances.changes.pipe(
            Stream.mapAccum(
                () => Option.none<Instances>(),
                (previous, listed) => {
                    const before = Option.getOrElse(previous, () => new Instances({ rows: [] }));
                    const appeared = listed.running.filter(({ instance }) => !before.isRunning(instance));
                    const disappeared = before.running.filter(({ instance }) => !listed.isRunning(instance));
                    return [Option.some(listed), Option.isSome(previous) && appeared.length + disappeared.length === 0 ? [] : [{ listed, appeared, disappeared, isFirst: Option.isNone(previous) }]] as const;
                },
            ),
        ),
        ({ listed, isFirst, ...listing }, context) => {
            const state = Context.get(context, Current);
            const lost = isFirst ? HashMap.toEntries(state.known).filter(([instance]) => !listed.isRunning(instance)) : [];
            const next = state.without(lost.map(([instance]) => instance)).listed(listing);
            const events = lost.map(([instance, bundle]) => ({ application: Option.match(Record.get(bundles, bundle), { onNone: () => bundle, onSome: Struct.get('name') }), instance, change: { _tag: 'gone' } }));
            return Equal.equals(next, state) ? Option.none() : Option.some({ state: Context.add(context, Current, next), ...(Array.isReadonlyArrayNonEmpty(events) && { notice: { event: events } }) });
        },
    );
});

// --- [WATCHES]

const watchAttached = Effect.gen(function* () {
    const [client, server, scope, failed, turns] = yield* Effect.all([AutomationClient, Server, Effect.scope, PubSub.unbounded<{ readonly row: Instance; readonly failure: Error }>(), RcMap.make({ lookup: Function.constant(Semaphore.make(1)) })]);
    const requestInTurn = <A, E>(instance: Id, request: Effect.Effect<A, E>) =>
        RcMap.get(turns, instance).pipe(
            Effect.flatMap((turn) => turn.withPermit(request)),
            Effect.scoped,
            Effect.forkIn(scope, { startImmediately: true }),
        );
    const isRunning = (instance: Id) => Effect.map(client.instances.get, (now) => now.isRunning(instance));
    yield* server.deliver(Stream.fromPubSub(failed), ({ row, failure }, context) => (Context.get(context, Current).isAttached(row) ? Option.some({ notice: { event: { application: row.name ?? row.identifier, instance: row.instance, change: { _tag: 'unwatched', failure: failure.message } } } }) : Option.none()));
    yield* Stream.zipLatestAll(server.states(Current), client.instances.changes, client.connections).pipe(
        Stream.mapAccum(
            () => HashMap.empty<Id, { readonly connection: number; readonly mode: typeof Instance.ObservationMode.Type }>(),
            (before, [states, instances, connection]) => {
                const attached = instances.running.filter((row) => states.some((state) => state.isAttached(row))).map((row) => ({ row, watch: { connection, mode: states.some(({ leased }) => HashSet.has(leased, row.instance)) ? ('active' as const) : ('passive' as const) } }));
                const watches = HashMap.fromIterable(attached.map(({ row, watch }) => [row.instance, watch] as const));
                const changed = attached.filter(({ row, watch }) => !Option.contains(HashMap.get(before, row.instance), watch));
                const detached = Array.fromIterable(HashMap.keys(before)).filter((instance) => !HashMap.has(watches, instance) && instances.isRunning(instance));
                const requests = [
                    ...changed.map(({ row, watch: { mode } }) => [row.instance, client.watch({ instance: row.instance, mode }).pipe(Effect.catch((error) => PubSub.publish(failed, { row, failure: error })))] as const),
                    ...detached.map((instance) => [instance, client.release({ instance }).pipe(Effect.ignore({ log: 'Warn', message: `${instance}: release failed, observed until exit` }))] as const),
                ];
                return [watches, requests] as const;
            },
        ),
        Stream.runForEach(([instance, request]) => requestInTurn(instance, request.pipe(Effect.raceFirst(client.exit(instance)), Effect.when(isRunning(instance))))),
        Effect.forkScoped,
    );
    return (instance: Id) => Effect.flatMap(requestInTurn(instance, client.watch({ instance, mode: 'active' })), Fiber.join);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class Target extends Context.Service<Target>()('@rasm/automation-tools/target', {
    make: Effect.fnUntraced(function* ({ source = () => Effect.succeedNone }: { readonly source?: ((application: Application) => ApplicationInterface['source']) | undefined } = {}) {
        const [client, catalog, server, { pressure }] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server, Host]);
        yield* server.persist(Current, TargetState);
        yield* followInstances;
        const watchActively = yield* watchAttached;

        const open = (application: Application, live: typeof Instance.Watched.Type) => Effect.map(Effect.cached(source(application)), (cached) => new ApplicationInterface({ application, live, source: cached }));
        const attach = <E, R>(lookup: (given: string, prefer?: HashSet.HashSet<string>) => Effect.Effect<Application, E, R>) =>
            Effect.fnUntraced(function* (given: string) {
                const held = yield* current;
                const row = yield* lookup(
                    Option.getOrElse(held.bundleOf(given), () => given),
                    held.attached,
                );
                const instances = yield* client.instances.get;
                yield* change((state) => {
                    const named = state.with({ named: Option.some(row.url.href) });
                    return Option.isNone(row.drivenBy) ? named.attach(row.url.href, instances) : named;
                });
                return row;
            });
        const ends = (name: string, followed: Stream.Stream<Option.Option<Instance>>, isFollowed: (instance: Id, instances: Instances) => boolean) => {
            const prompts = client.changes.pipe(
                Stream.filterMap((event) => (event.change._tag === 'prompting' ? Result.succeed({ instance: event.instance, prompt: Struct.pick(event.change, ['container']) }) : Result.failVoid)),
                Stream.mapEffect(({ instance, prompt }) => Effect.map(client.instances.get, (instances) => ({ instance, prompt, instances }))),
                Stream.filter(({ instance, instances }) => isFollowed(instance, instances)),
                Stream.mapEffect(({ instance, prompt, instances }) => endOf(name, instances.get(instance), prompt)),
            );
            const interruptions = followed.pipe(
                Stream.filter(Option.match({ onNone: Function.constTrue, onSome: ({ state }) => isInterrupting(state) })),
                Stream.mapEffect((seen) => endOf(name, seen)),
            );
            return Stream.merge(prompts, interruptions);
        };
        const endsOf = (name: string, instance: Id, followed = client.follow(instance)) => ends(name, followed, Equal.equals(instance));
        const lease = Effect.fnUntraced(function* (taken: TargetState['leases']) {
            const [instances, { returnEarly }] = yield* Effect.all([client.instances.get, ToolCall]);
            yield* Effect.acquireRelease(
                change((state) => state.with({ leases: [...state.leases, ...taken] })),
                Effect.fnUntraced(function* () {
                    const left = yield* client.instances.get;
                    const released = taken.filter((each) => each._tag !== 'quitting' || left.isRunning(each.instance));
                    yield* change((state) => state.release(released));
                }),
            );
            const listed = (instance: Id) => Stream.dropWhile(client.follow(instance), Option.isNone);
            const early = taken.flatMap(
                InstanceLease.match({
                    using: Array.empty<ReturnType<typeof endsOf>>,
                    launching: ({ instance, name }) => [endsOf(name, instance, listed(instance))],
                    quitting: ({ instance }) => Option.toArray(instances.get(instance)).map(({ name, identifier }) => endsOf(name ?? identifier, instance, Stream.takeWhile(listed(instance), Option.exists(Instance.isAlive)))),
                }),
            );
            yield* Array.isReadonlyArrayNonEmpty(early) ? returnEarly(Stream.mergeAll(early, { concurrency: 'unbounded' })) : Effect.void;
        });

        return {
            lease,
            find: attach(catalog.find),
            findUnclaimed: attach(catalog.findUnclaimed),
            current: Effect.gen(function* () {
                const [state, instances, listed] = yield* Effect.all([current, client.instances.get, catalog.byBundle]);
                const found = Option.flatMap(state.target, ({ bundle, instance }) => Option.all({ application: Record.get(listed, bundle), seen: Option.filter(instances.get(instance), Instance.isAlive) }));
                const last = Option.flatMap(Option.firstSomeOf([Option.map(state.target, Struct.get('bundle')), state.named]), (bundle) => Record.get(listed, bundle));
                const { application, seen } = yield* Effect.fromOption(found, () =>
                    Option.match(last, {
                        onNone: () => {
                            const present = instances.rows.filter((each) => hasPresence(each.state)).flatMap(({ url }) => Option.toArray(Record.get(listed, url.href)));
                            const names = Array.dedupe(present.filter(({ drivenBy }) => Option.isNone(drivenBy)).map(Struct.get('name')));
                            return AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', ...(Array.isReadonlyArrayNonEmpty(names) && { showing: names }) }, 'handle');
                        },
                        onSome: (named) => {
                            const [matched] = state.matching(instances, named).matched;
                            const status = matched?.state._tag === 'failed' ? matched.state.failure.message : (matched?.state._tag ?? 'not running');
                            return AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', status }, named.name);
                        },
                    }),
                );
                const { instance } = seen;
                const live = isWatched(seen) ? seen : yield* Effect.raceFirst(watchActively(instance), Effect.andThen(client.exit(instance), AutomationToolsError.of({ _tag: 'WatchEnded' }, instance)));
                yield* lease([InstanceLease.cases.using.make({ instance })]);
                return yield* open(application, live);
            }),
            held: Effect.gen(function* () {
                const [handle, listed] = yield* Effect.all([Handle.current, catalog.byBundle]);
                const state = yield* handle.pipe(
                    Option.map((each) => each.get(Current)),
                    Effect.transposeOption,
                );
                return Option.flatMap(Option.flatMap(state, Struct.get('target')), ({ bundle, instance }) => Option.map(Record.get(listed, bundle), (application) => ({ application, instance })));
            }),
            set: Effect.fnUntraced(function* (application: Application, instance: Id) {
                const before = yield* current;
                const { href } = application.url;
                yield* change((state) => state.with({ target: Option.some({ bundle: href, instance }), named: Option.some(href), attached: HashSet.add(state.attached, href), seen: HashMap.set(state.seen, instance, href), opened: HashSet.add(state.opened, instance) }));
                const live = yield* Effect.onError(watchActively(instance), () => change(({ leases }) => new TargetState({ ...before, leases })));
                return yield* open(application, live);
            }),
            returnEarly: (application: Pick<Application, 'name' | 'url' | 'identifier'>, instance?: Id) => {
                const front = (instances: Instances) => Array.head(instances.of(application).here);
                const followed = instance === undefined ? ends(application.name, Stream.map(client.instances.changes, front), (prompting, instances) => Option.exists(front(instances), (row) => row.instance === prompting)) : endsOf(application.name, instance);
                return ToolCall.use(({ returnEarly }) => returnEarly(followed));
            },
            condition: Effect.fnUntraced(function* (instances: readonly Id[], isTroubled: boolean = false) {
                const [listed, session] = yield* Effect.all([client.instances.get, client.session]);
                const isUnderPressure = isTroubled || instances.some((instance) => Option.exists(listed.get(instance), ({ state }) => state._tag !== 'running' || state.status._tag !== 'responding'));
                const pressureRead = yield* isUnderPressure ? pressure.pipe(AutomationError.toResult, Effect.asSome) : Effect.succeedNone;
                return { ...session.pipe(Option.filter(Predicate.not(Equal.equals(AutomationRpcs.LoginSession.make({})))), Option.bindTo('session'), Option.getOrUndefined), ...pressureRead.pipe(Option.bindTo('pressure'), Option.getOrUndefined) };
            }),
        };
    }),
}) {
    static readonly InstanceLease = InstanceLease;
    static readonly layer = (options?: Parameters<typeof Target.make>[0]) => Layer.effect(Target, Target.make(options));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target };
