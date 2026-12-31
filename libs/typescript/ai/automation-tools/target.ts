import { DarwinHost } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Context, Effect, Equal, Function, HashMap, HashSet, Layer, Number, Option, PubSub, Record, Result, Schema, Stream, Struct } from 'effect';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { TargetState } from '#/target-state';

// --- [VALUES] --------------------------------------------------------------------------

const { Current } = TargetState;

// --- [TYPES] ---------------------------------------------------------------------------

type Application = typeof ApplicationCatalog.Application.Type;
type Id = Instance['instance'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const isInterrupting = Instance.State.matchOrElse({ running: ({ status, windows }) => windows.some(Struct.get('prompting')) || status._tag === 'unresponsive', failed: Function.constFalse }, Function.constTrue);
const isResponding = Instance.State.matchOrElse({ running: ({ status }) => status._tag === 'responding' }, Function.constFalse);
const hasStatusItem = Instance.State.matchOrElse({ running: ({ statusItems }) => Option.exists(Option.flatMap(Option.fromUndefinedOr(statusItems), Result.getSuccess), Number.isGreaterThan(0)) }, Function.constFalse);
const hasPresence = (state: Instance['state']) => Instance.windows(state).some(Struct.get('presented')) || hasStatusItem(state);

const current = Handle.use((handle) => handle.get(Current));
const change = (step: (state: TargetState) => TargetState) => Handle.use((handle) => handle.update(Current, step));
const selection = ({ bundle, instance }: NonNullable<TargetState['opening']['candidate']>, listed: Record.ReadonlyRecord<string, Application>) => Option.map(Record.get(listed, bundle), (application) => ({ application, instance }));

const refuseTarget = (state: TargetState, instances: Instances, listed: Record.ReadonlyRecord<string, Application>) => {
    const { selected, lastBundle } = state;
    const last = Option.flatMap(Option.firstSomeOf([Option.map(selected, Struct.get('bundle')), lastBundle]), (bundle) => Record.get(listed, bundle));
    const present = instances.entries.filter(({ state: instanceState }) => hasPresence(instanceState)).flatMap(({ url }) => Option.toArray(Record.get(listed, url.href)));
    const showing = Array.dedupe(present.filter(({ drivenBy }) => Option.isNone(drivenBy)).map(Struct.get('name')));
    const statusOf = (application: Application) => Option.match(Array.head(state.matching(instances, application).matched), { onNone: () => 'not running', onSome: ({ state: instanceState }) => (instanceState._tag === 'failed' ? instanceState.failure.message : instanceState._tag) });
    return Option.match(last, {
        onNone: () => AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', ...(Array.isReadonlyArrayNonEmpty(showing) && { showing }) }, 'handle'),
        onSome: (application) => AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', status: statusOf(application) }, application.name),
    });
};

const encodeInterruption = Schema.encodeEffect(Schema.toCodecJson(Schema.Struct({ application: Schema.String, container: Schema.optionalKey(InstanceEvent.fields.change.cases.prompting.fields.container), state: Schema.optionalKey(Instance.State) })));
const interruptionOf = (application: string, instance: Option.Option<Instance>, prompt?: Pick<Extract<InstanceEvent['change'], { readonly _tag: 'prompting' }>, 'container'>) => Effect.orDie(encodeInterruption({ application, ...prompt, ...instance.pipe(Option.map(Struct.pick(['state'])), Option.getOrUndefined) }));

const followInstances = Effect.gen(function* () {
    const [client, catalog, server] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server]);
    const names = Effect.orElseSucceed(catalog.byBundle, Record.empty<string, Application>);
    yield* server.deliver(
        client.instances.changes.pipe(
            Stream.mapAccum(
                () => Option.none<Instances>(),
                (previous, listed) => {
                    const before = Option.getOrElse(previous, () => Instances.empty);
                    const appeared = listed.running.filter(({ instance }) => !before.isRunning(instance));
                    const disappeared = before.running.filter(({ instance }) => !listed.isRunning(instance));
                    return [Option.some(listed), Option.isSome(previous) && appeared.length + disappeared.length === 0 ? [] : [{ listed, appeared, disappeared, isFirst: Option.isNone(previous) }]] as const;
                },
            ),
            Stream.mapEffect((listing) => Effect.map(listing.isFirst ? names : Effect.succeed(Record.empty<string, Application>()), (bundles) => ({ ...listing, bundles }))),
        ),
        ({ listed, isFirst, bundles, ...listing }, context) => {
            const state = Context.get(context, Current);
            const issuedBefore = isFirst ? Array.fromIterable(HashMap.keys(state.issued)).filter((instance) => !listed.isRunning(instance)) : [];
            const exitedInstances = isFirst ? HashMap.toEntries(state.bundleByKnownInstance).filter(([instance]) => !listed.isRunning(instance)) : [];
            const next = state.removeInstances([...exitedInstances.map(([instance]) => instance), ...issuedBefore]).updateInstances(listing);
            const events = exitedInstances.map(([instance, bundle]) => ({ application: Option.match(Record.get(bundles, bundle), { onNone: () => bundle, onSome: Struct.get('name') }), instance, change: { _tag: 'gone' } }));
            return Equal.equals(next, state) ? Option.none() : Option.some({ state: Context.add(context, Current, next), ...(Array.isReadonlyArrayNonEmpty(events) && { notice: { event: events } }) });
        },
    );
});

const watchAttached = Effect.gen(function* () {
    const [client, server, scope, failed] = yield* Effect.all([AutomationClient, Server, Effect.scope, PubSub.unbounded<{ readonly connection: number; readonly row: Instance; readonly failure: Error }>()]);
    yield* server.deliver(Stream.fromPubSub(failed), ({ connection, row, failure }, context) =>
        client.connection === connection && Context.get(context, Current).isAttached(row) && Option.isNone(client.watchId(row.instance))
            ? Option.some({ notice: { event: { application: row.name ?? row.identifier, instance: row.instance, change: { _tag: 'unwatched', failure: failure.message } }, key: `${row.instance}/unwatched` } })
            : Option.none(),
    );
    const demand = server.states(Current).pipe(
        Stream.map((states) => ({ active: HashSet.fromIterable(states.values().flatMap(Struct.get('leased'))), bundles: HashSet.fromIterable(states.values().flatMap(Struct.get('attached'))) })),
        Stream.changes,
    );
    yield* client.connections.pipe(
        Stream.switchMap((connection) =>
            Stream.zipLatest(demand, client.instances.changes).pipe(
                Stream.mapAccum(
                    () => ({ requested: HashMap.empty<Id, typeof Instance.ObservationMode.Type>(), listing: Instances.empty }),
                    ({ requested, listing }, [{ active, bundles }, instances]) => {
                        const attached = instances.running.flatMap((row) => {
                            const leased = HashSet.has(active, row.instance);
                            const mode = leased ? 'active' : 'passive';
                            return leased || HashSet.has(bundles, row.url.href) ? [{ row, mode } as const] : [];
                        });
                        const modes = HashMap.fromIterable(attached.map(({ row, mode }) => [row.instance, mode] as const));
                        const changed = attached.filter(({ row: { instance }, mode }) => !Option.contains(HashMap.get(requested, instance), mode) || (instances !== listing && Option.isNone(client.watchId(instance))));
                        const detached = instances.running.filter(({ instance }) => HashMap.has(requested, instance) && !HashMap.has(modes, instance));
                        return [
                            { requested: modes, listing: instances },
                            [
                                ...changed.map(({ row, mode }) => [row.instance, client.watch({ instance: row.instance, mode }, connection).pipe(Effect.catch((error) => PubSub.publish(failed, { connection, row, failure: error })))] as const),
                                ...detached.map(({ instance }) => [instance, client.release({ instance }, connection).pipe(Effect.ignore({ log: 'Warn', message: `${instance}: release failed, observed until exit` }))] as const),
                            ],
                        ] as const;
                    },
                ),
            ),
        ),
        Stream.runForEach(([instance, request]) => Effect.asVoid(request).pipe(Effect.raceFirst(client.awaitExit(instance)), Effect.ignore({ log: 'Warn', message: `${instance}: observation connection ended` }), Effect.forkIn(scope, { startImmediately: true }))),
        Effect.forkScoped,
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class Target extends Context.Service<Target>()('@rasm/automation-tools/target', {
    make: Effect.fnUntraced(function* ({ source = () => Effect.succeedNone }: { readonly source?: ((application: Application, watched: typeof Instance.Watched.Type) => ApplicationInterface['source']) | undefined } = {}) {
        const [client, catalog, server, { pressure }] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server, DarwinHost]);
        yield* server.persist(Current, TargetState);
        yield* followInstances;
        yield* watchAttached;
        const watch = (instance: Id, connection: number) => Effect.raceFirst(client.watch({ instance, mode: 'active' }, connection), Effect.andThen(client.awaitExit(instance), AutomationToolsError.of({ _tag: 'WatchEnded' }, instance)));
        const open = Effect.fnUntraced(function* (application: Application, instance: Id, opening: number, connection: number) {
            const association = yield* watch(instance, connection);
            return new ApplicationInterface({ application, ...association, opening, source: yield* Effect.cached(source(application, association.watched)) });
        });
        const beginOpen = Handle.use((handle) =>
            handle.modify(Current, (state) => {
                const revision = state.opening.revision + 1;
                return [revision, state.with({ opening: { revision } })] as const;
            }),
        );
        const find = (lookup: typeof catalog.find) => (query: string) =>
            Effect.flatMap(current, (state) =>
                lookup(
                    Option.getOrElse(state.bundleOf(query), () => query),
                    state.attached,
                ),
            );
        const interruptionsOf = (name: string, followed: Stream.Stream<Option.Option<Instance>>, isFollowed: (instance: Id, instances: Instances) => boolean) => {
            const prompts = client.events.pipe(
                Stream.filterMap(({ event, ...received }) => (event.change._tag === 'prompting' ? Result.succeed({ received: { ...received, event }, instance: event.instance, prompt: Struct.pick(event.change, ['container']) }) : Result.failVoid)),
                Stream.filterMapEffect(({ received, instance, prompt }) =>
                    Effect.gen(function* () {
                        const listed = yield* Effect.orElseSucceed(client.instances.get, () => Instances.empty);
                        return client.isLive(received) && isFollowed(instance, listed) ? Result.succeed(yield* interruptionOf(name, listed.get(instance), prompt)) : Result.failVoid;
                    }),
                ),
            );
            const interruptingStates = followed.pipe(
                Stream.filter(Option.match({ onNone: Function.constTrue, onSome: ({ state }) => isInterrupting(state) })),
                Stream.mapEffect((row) => interruptionOf(name, row)),
            );
            return Stream.merge(prompts, interruptingStates);
        };
        const instanceInterruptionsOf = (name: string, instance: Id, followed = client.follow(instance)) => interruptionsOf(name, followed, Equal.equals(instance));
        const lease = Effect.fnUntraced(function* (leases: TargetState['leases']) {
            yield* Effect.acquireRelease(
                change((state) => state.with({ leases: [...state.leases, ...leases] })),
                Effect.fnUntraced(function* () {
                    const remaining = yield* leases.some(({ _tag }) => _tag === 'quitting') ? Effect.option(client.instances.get) : Effect.succeedNone;
                    const released = leases.filter((each) => each._tag !== 'quitting' || Option.isNone(remaining) || remaining.value.isRunning(each.instance));
                    yield* change((state) => state.release(released));
                }),
            );
            const interruptionStreams = leases
                .filter((each) => each._tag !== 'using')
                .map(({ instance, name, _tag }) => {
                    const listed = Stream.dropWhile(client.follow(instance), Option.isNone);
                    return instanceInterruptionsOf(name, instance, _tag === 'quitting' ? Stream.takeWhile(listed, Option.exists(Instance.isRunning)) : listed);
                });
            yield* Array.isReadonlyArrayNonEmpty(interruptionStreams) ? ToolCall.use(({ returnEarly }) => returnEarly(Stream.mergeAll(interruptionStreams, { concurrency: 'unbounded' }))) : Effect.void;
        });
        return {
            beginOpen,
            lease,
            watch,
            find: Effect.fnUntraced(function* (query: string) {
                const [row, listed] = yield* Effect.all([find(catalog.find)(query), Effect.result(client.instances.get)], { concurrency: 'unbounded' });
                yield* change((state) => {
                    const next = state.with({ lastBundle: Option.some(row.url.href) });
                    return Option.isNone(row.drivenBy) ? Result.match(listed, { onFailure: () => next.with({ attached: HashSet.add(next.attached, row.url.href) }), onSuccess: (instances) => next.attach(row.url.href, instances) }) : next;
                });
                return { row, listed };
            }),
            findUnclaimed: find(catalog.findUnclaimed),
            current: Effect.gen(function* () {
                const { connection } = client;
                const [state, instances, listed] = yield* Effect.all([current, client.instances.get, catalog.byBundle]);
                const target = state.selected.pipe(
                    Option.flatMap((selected) => selection(selected, listed)),
                    Option.map((selected) => ({ ...selected, row: instances.get(selected.instance) })),
                    Option.filter(({ instance, row }) => Option.match(row, { onNone: () => state.opening.candidate?.instance === instance, onSome: Instance.isRunning })),
                );
                const { application, instance } = yield* Effect.fromOption(target, () => refuseTarget(state, instances, listed));
                yield* lease([{ _tag: 'using', instance }]);
                return yield* Effect.tap(open(application, instance, state.opening.revision, connection), ({ ensureAttached }) => ensureAttached);
            }),
            currentOption: Effect.gen(function* () {
                const state = yield* Effect.transposeOption(Option.map(yield* Handle.current, (handle) => handle.get(Current)));
                const selected = Option.flatMap(state, Struct.get('selected'));
                return yield* Option.match(selected, { onNone: () => Effect.succeedNone, onSome: (value) => Effect.map(catalog.byBundle, (listed) => selection(value, listed)) });
            }),
            set: Effect.fnUntraced(function* (application: Application, instance: Id, opening?: number, connection: number = client.connection) {
                const revision = opening ?? (yield* beginOpen);
                const handle = yield* Handle;
                const candidate = { bundle: application.url.href, instance };
                const preempted = AutomationToolsError.of({ _tag: 'TargetPreempted' }, application.name);
                const selected = (state: TargetState) => state.opening.revision === revision && Equal.equals(state.opening.candidate, candidate);
                const enter = handle.modify(Current, (state) => (state.opening.revision === revision ? [true, state.with({ opening: { revision, candidate } })] : [false, state]));
                const settle = (target: ApplicationInterface) => handle.modify(Current, (state) => (selected(state) && Option.contains(client.watchId(instance), target.association) ? [true, state.select(candidate)] : [false, state]));
                const clear = change((state) => (selected(state) ? state.with({ opening: { revision } }) : state));
                return yield* Effect.gen(function* () {
                    yield* Effect.filterOrFail(enter, Boolean, () => preempted);
                    const target = yield* open(application, instance, revision, connection);
                    yield* Effect.filterOrFail(settle(target), Boolean, () => preempted);
                    return target;
                }).pipe(Effect.ensuring(clear));
            }),
            returnEarly: (application: Pick<Application, 'name' | 'url' | 'identifier'>, instance?: Id) => {
                const front = (instances: Instances) => Array.head(instances.ofApplication(application).sameBundle);
                const followed = instance === undefined ? interruptionsOf(application.name, Stream.map(client.instances.changes, front), (prompting, instances) => Option.exists(front(instances), (row) => row.instance === prompting)) : instanceInterruptionsOf(application.name, instance);
                return ToolCall.use(({ returnEarly }) => returnEarly(followed));
            },
            hostState: Effect.fnUntraced(function* (instances: readonly Id[], isTroubled: boolean = false) {
                const [listed, session] = yield* Effect.all([isTroubled || Array.isReadonlyArrayEmpty(instances) ? Effect.succeedNone : Effect.option(client.instances.get), client.session]);
                const isUnderPressure = isTroubled || Option.exists(listed, (inventory) => instances.some((instance) => Option.exists(inventory.get(instance), ({ state }) => !isResponding(state))));
                const restricted = Option.filter(session, ({ onConsole, locked, asleep, secureInput }) => !onConsole || locked === true || asleep || secureInput !== undefined);
                return { ...(Option.isSome(restricted) && { session: restricted.value }), ...(isUnderPressure && { pressure: yield* AutomationError.toResult(pressure) }) };
            }),
        };
    }),
}) {
    static readonly layer = (options?: Parameters<typeof Target.make>[0]) => Layer.effect(Target, Target.make(options));

    static readonly hasStatusItem = hasStatusItem;
    static readonly isResponding = isResponding;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target };
