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
import { Array, Context, Effect, Equal, Function, HashMap, HashSet, Layer, Match, Number, Option, PubSub, RcMap, Record, Result, Schema, Semaphore, Stream, Struct } from 'effect';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { TargetState } from '#/target-state';

// --- [TYPES] ---------------------------------------------------------------------------

type Id = Instance['instance'];
type Application = typeof ApplicationCatalog.Application.Type;

const { Current } = TargetState;

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeInterruption = Schema.encodeEffect(Schema.toCodecJson(Schema.Struct({ application: Schema.String, container: Schema.optionalKey(InstanceEvent.fields.change.cases.prompting.fields.container), state: Schema.optionalKey(Instance.State) })));
const isWatched = Schema.is(Instance.Watched);
const isInterrupting = Instance.State.matchOrElse({ running: ({ status, windows }) => windows.some(Struct.get('prompting')) || status._tag === 'unresponsive', failed: Function.constFalse }, Function.constTrue);
const isResponding = Instance.State.matchOrElse({ running: ({ status }) => status._tag === 'responding' }, Function.constFalse);
const hasStatusItem = Instance.State.matchOrElse({ running: ({ statusItems }) => Option.exists(Option.flatMap(Option.fromUndefinedOr(statusItems), Result.getSuccess), Number.isGreaterThan(0)) }, Function.constFalse);
const hasPresence = (state: Instance['state']) => Instance.windows(state).some(Struct.get('presented')) || hasStatusItem(state);

const current = Handle.use((handle) => handle.get(Current));
const change = (step: (state: TargetState) => TargetState) => Handle.use((handle) => handle.update(Current, step));

const interruptionOf = (application: string, instance: Option.Option<Instance>, prompt?: Pick<Extract<InstanceEvent['change'], { readonly _tag: 'prompting' }>, 'container'>) => Effect.orDie(encodeInterruption({ application, ...prompt, ...instance.pipe(Option.map(Struct.pick(['state'])), Option.getOrUndefined) }));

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

// --- [LISTING]

const followInstances = Effect.gen(function* () {
    const [client, catalog, server] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server]);
    const names = Effect.orElseSucceed(catalog.byBundle, Record.empty<string, Application>);
    yield* server.deliver(
        client.instances.changes.pipe(
            Stream.mapAccum(
                () => Option.none<Instances>(),
                (previous, listed) => {
                    const before = Option.getOrElse(previous, () => new Instances({ entries: [] }));
                    const appeared = listed.running.filter(({ instance }) => !before.isRunning(instance));
                    const disappeared = before.running.filter(({ instance }) => !listed.isRunning(instance));
                    return [Option.some(listed), Option.isSome(previous) && appeared.length + disappeared.length === 0 ? [] : [{ listed, appeared, disappeared, isFirst: Option.isNone(previous) }]] as const;
                },
            ),
            Stream.mapEffect((listing) => Effect.map(listing.isFirst ? names : Effect.succeed(Record.empty<string, Application>()), (bundles) => ({ ...listing, bundles }))),
        ),
        ({ listed, isFirst, bundles, ...listing }, context) => {
            const state = Context.get(context, Current);
            const exitedInstances = isFirst ? HashMap.toEntries(state.bundleByKnownInstance).filter(([instance]) => !listed.isRunning(instance)) : [];
            const next = state.removeInstances(exitedInstances.map(([instance]) => instance)).updateInstances(listing);
            const events = exitedInstances.map(([instance, bundle]) => ({ application: Option.match(Record.get(bundles, bundle), { onNone: () => bundle, onSome: Struct.get('name') }), instance, change: { _tag: 'gone' } }));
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
        );
    const isRunning = (instance: Id) =>
        client.instances.get.pipe(
            Effect.map((now) => now.isRunning(instance)),
            Effect.orElseSucceed(Function.constFalse),
        );
    yield* server.deliver(Stream.fromPubSub(failed), ({ row, failure }, context) => (Context.get(context, Current).isAttached(row) ? Option.some({ notice: { event: { application: row.name ?? row.identifier, instance: row.instance, change: { _tag: 'unwatched', failure: failure.message } } } }) : Option.none()));
    yield* Stream.zipLatestAll(Stream.changes(server.states(Current)), client.instances.changes, client.connections).pipe(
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
        Stream.runForEach(([instance, request]) => requestInTurn(instance, request.pipe(Effect.raceFirst(client.awaitExit(instance)), Effect.when(isRunning(instance)), Effect.ignore({ log: 'Warn', message: `${instance}: observation connection ended` }))).pipe(Effect.forkIn(scope, { startImmediately: true }))),
        Effect.forkScoped,
    );
    return (instance: Id) => requestInTurn(instance, client.watch({ instance, mode: 'active' }));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class Target extends Context.Service<Target>()('@rasm/automation-tools/target', {
    make: Effect.fnUntraced(function* ({ source = () => Effect.succeedNone }: { readonly source?: ((application: Application, watched: typeof Instance.Watched.Type) => ApplicationInterface['source']) | undefined } = {}) {
        const [client, catalog, server, { pressure }] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server, DarwinHost]);
        yield* server.persist(Current, TargetState);
        yield* followInstances;
        const watchActively = yield* watchAttached;

        const open = (application: Application, watched: typeof Instance.Watched.Type) => Effect.map(Effect.cached(source(application, watched)), (cached) => new ApplicationInterface({ application, watched, source: cached }));
        const watch = (instance: Id) => Effect.raceFirst(watchActively(instance), Effect.andThen(client.awaitExit(instance), AutomationToolsError.of({ _tag: 'WatchEnded' }, instance)));
        const beginOpen = Handle.use((handle) =>
            handle.modify(Current, (state) => {
                const revision = state.opening.revision + 1;
                return [revision, state.with({ opening: { revision } })] as const;
            }),
        );
        const find = (lookup: typeof catalog.find) =>
            Effect.fnUntraced(function* (query: string) {
                const before = yield* current;
                return yield* lookup(
                    Option.getOrElse(before.bundleOf(query), () => query),
                    before.attached,
                );
            });
        const interruptionsOf = (name: string, followed: Stream.Stream<Option.Option<Instance>>, isFollowed: (instance: Id, instances: Instances) => boolean) => {
            const prompts = client.events.pipe(
                Stream.filterMap((event) => (event.change._tag === 'prompting' ? Result.succeed({ instance: event.instance, prompt: Struct.pick(event.change, ['container']) }) : Result.failVoid)),
                Stream.mapEffect(({ instance, prompt }) => Effect.map(Effect.option(client.instances.get), (instances) => ({ instance, prompt, instances }))),
                Stream.filter(({ instance, instances }) =>
                    isFollowed(
                        instance,
                        Option.getOrElse(instances, () => new Instances({ entries: [] })),
                    ),
                ),
                Stream.mapEffect(({ instance, prompt, instances }) =>
                    interruptionOf(
                        name,
                        Option.flatMap(instances, (each) => each.get(instance)),
                        prompt,
                    ),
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
            const followOnceListed = (instance: Id) => Stream.dropWhile(client.follow(instance), Option.isNone);
            const interruptionStreams = leases.flatMap(
                Match.typeTags<TargetState['leases'][number]>()({
                    using: Array.empty<ReturnType<typeof instanceInterruptionsOf>>,
                    launching: ({ instance, name }) => [instanceInterruptionsOf(name, instance, followOnceListed(instance))],
                    quitting: ({ instance, name }) => [instanceInterruptionsOf(name, instance, Stream.takeWhile(followOnceListed(instance), Option.exists(Instance.isRunning)))],
                }),
            );
            yield* Array.isReadonlyArrayNonEmpty(interruptionStreams) ? ToolCall.use(({ returnEarly }) => returnEarly(Stream.mergeAll(interruptionStreams, { concurrency: 'unbounded' }))) : Effect.void;
        });

        return {
            beginOpen,
            lease,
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
                const [state, instances, listed] = yield* Effect.all([current, client.instances.get, catalog.byBundle]);
                const target = Option.flatMap(state.selected, ({ bundle, instance }) => Option.map(Record.get(listed, bundle), (application) => ({ application, instance, row: instances.get(instance) }))).pipe(
                    Option.filter(({ instance, row }) => Option.match(row, { onNone: () => state.opening.candidate?.instance === instance, onSome: Instance.isRunning })),
                );
                const { application, instance, row } = yield* Effect.fromOption(target, () => refuseTarget(state, instances, listed));
                yield* lease([{ _tag: 'using', instance }]);
                const watched = yield* Option.match(Option.filter(row, isWatched), { onNone: () => watch(instance), onSome: Effect.succeed });
                return yield* open(application, watched);
            }),
            currentOption: Effect.gen(function* () {
                const handle = yield* Handle.current;
                const state = yield* handle.pipe(
                    Option.map((each) => each.get(Current)),
                    Effect.transposeOption,
                );
                return yield* Option.match(Option.flatMap(state, Struct.get('selected')), { onNone: () => Effect.succeedNone, onSome: ({ bundle, instance }) => Effect.map(catalog.byBundle, (listed) => Option.map(Record.get(listed, bundle), (application) => ({ application, instance }))) });
            }),
            set: Effect.fnUntraced(function* (application: Application, instance: Id, opening?: number) {
                const revision = opening ?? (yield* beginOpen);
                const handle = yield* Handle;
                const candidate = { bundle: application.url.href, instance };
                const preempted = AutomationToolsError.of({ _tag: 'TargetPreempted' }, application.name);
                const selected = (state: TargetState) => state.opening.revision === revision && Equal.equals(state.opening.candidate, candidate);
                const enter = handle.modify(Current, (state) => (state.opening.revision === revision ? [true, state.with({ opening: { revision, candidate } })] : [false, state]));
                const settle = handle.modify(Current, (state) => (selected(state) ? [true, state.select(candidate)] : [false, state]));
                const clear = change((state) => (selected(state) ? state.with({ opening: { revision } }) : state));
                return yield* Effect.gen(function* () {
                    yield* Effect.filterOrFail(enter, Boolean, () => preempted);
                    const target = yield* Effect.flatMap(watch(instance), (watched) => open(application, watched));
                    yield* Effect.filterOrFail(settle, Boolean, () => preempted);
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
                const pressureRead = yield* isUnderPressure ? pressure.pipe(AutomationError.toResult, Effect.asSome) : Effect.succeedNone;
                return {
                    ...session.pipe(
                        Option.filter(({ onConsole, locked, asleep, secureInput }) => !onConsole || locked || asleep || secureInput !== undefined),
                        Option.bindTo('session'),
                        Option.getOrUndefined,
                    ),
                    ...pressureRead.pipe(Option.bindTo('pressure'), Option.getOrUndefined),
                };
            }),
        };
    }),
}) {
    static readonly isResponding = isResponding;
    static readonly hasStatusItem = hasStatusItem;
    static readonly layer = (options?: Parameters<typeof Target.make>[0]) => Layer.effect(Target, Target.make(options));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target };
