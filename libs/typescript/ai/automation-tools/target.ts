import { Host } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server, ServerHandle } from '@rasm/mcp/server';
import { Array, Context, Effect, Equal, Function, HashMap, HashSet, Layer, Number, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { TargetState } from '#/target-state';
import { TargetWatches } from '#/target-watches';

// --- [TYPES] ---------------------------------------------------------------------------

type Application = typeof ApplicationCatalog.Application.Type;

const { InstanceLease } = TargetState;

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEnd = Schema.encodeEffect(Schema.toCodecJson(Schema.Struct({ application: Schema.String, container: Schema.optionalKey(InstanceEvent.fields.change.cases.prompting.fields.container), state: Schema.optionalKey(Instance.State) })));
const isWatched = Schema.is(Instance.Watched);
const isInterrupting = Instance.State.matchOrElse({ running: ({ status, windows }) => windows.some(Struct.get('prompting')) || status._tag === 'unresponsive', failed: Function.constFalse }, Function.constTrue);
const hasPresence = Instance.State.matchOrElse({ running: ({ windows, statusItems }) => windows.some(Struct.get('presented')) || Option.exists(Option.flatMap(Option.fromUndefinedOr(statusItems), Result.getSuccess), Number.isGreaterThan(0)) }, Function.constFalse);

const change = (step: (state: TargetState) => TargetState) => ServerHandle.use((handle) => handle.update(TargetState.Current, step));

const attach = <E, R>(lookup: (catalog: ApplicationCatalog['Service']) => (given: string, prefer?: HashSet.HashSet<string>) => Effect.Effect<Application, E, R>) =>
    Effect.fnUntraced(function* (given: string) {
        const [catalog, handle, client] = yield* Effect.all([ApplicationCatalog, ServerHandle, AutomationClient]);
        const current = yield* handle.get(TargetState.Current);
        const row = yield* lookup(catalog)(
            Option.getOrElse(current.bundleOf(given), () => given),
            current.attached,
        );
        const instances = yield* client.instances.get;
        yield* change((state) => {
            const named = state.with({ named: Option.some(row.url.href) });
            return Option.isNone(row.drivenBy) ? named.attach(row.url.href, instances) : named;
        });
        return row;
    });

// --- [ENDS]

const endOf =
    (application: string, stated: Partial<Pick<Extract<InstanceEvent['change'], { readonly _tag: 'prompting' }>, 'container'>> = {}) =>
    (instance: Option.Option<Instance>) =>
        Effect.orDie(encodeEnd({ application, ...stated, ...instance.pipe(Option.map(Struct.pick(['state'])), Option.getOrUndefined) }));
const interruptions = <E, R>(application: string, followed: Stream.Stream<Option.Option<Instance>, E, R>) => followed.pipe(Stream.filter(Option.match({ onNone: Function.constTrue, onSome: ({ state }) => isInterrupting(state) })), Stream.mapEffect(endOf(application)));
const interrupted = ({ changes, follow, instances }: AutomationClient['Service'], application: string, instance: Instance['instance'], followed = follow(instance)) =>
    changes.pipe(
        Stream.filterMap((event) => (event.instance === instance && event.change._tag === 'prompting' ? Result.succeed(event.change.container) : Result.failVoid)),
        Stream.mapEffect((container) => Effect.flatMap(instances.get, (rows) => endOf(application, { container })(rows.get(instance)))),
        Stream.merge(interruptions(application, followed)),
    );

const lease = Effect.fnUntraced(function* (taken: TargetState['leases']) {
    const [client, { returnEarly }] = yield* Effect.all([AutomationClient, ToolCall]);
    const instances = yield* client.instances.get;
    yield* Effect.acquireRelease(
        change((state) => state.with({ leases: [...state.leases, ...taken] })),
        Effect.fnUntraced(function* () {
            const left = yield* client.instances.get;
            const released = taken.filter((each) => each._tag !== 'quitting' || left.isRunning(each.instance));
            yield* change((state) => state.release(released));
        }),
    );
    const listed = (instance: Instance['instance']) => Stream.dropWhile(client.follow(instance), Option.isNone);
    const early = taken.flatMap(
        InstanceLease.match({
            using: Array.empty<ReturnType<typeof interrupted>>,
            launching: ({ instance, name }) => [interrupted(client, name, instance, listed(instance))],
            quitting: ({ instance }) => Option.toArray(instances.get(instance)).map(({ name, identifier }) => interrupted(client, name ?? identifier, instance, Stream.takeWhile(listed(instance), Option.exists(Instance.isAlive)))),
        }),
    );
    yield* Array.isReadonlyArrayNonEmpty(early) ? returnEarly(Stream.mergeAll(early, { concurrency: 'unbounded' })) : Effect.void;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Target = Object.assign(TargetState.Current, {
    InstanceLease,
    lease,
    blocking: (application: string, find: (instances: Instances) => Option.Option<Instance>) => Effect.map(AutomationClient, ({ instances }) => interruptions(application, Stream.map(instances.changes, find))),
    find: attach(Struct.get('find')),
    findUnclaimed: attach(Struct.get('findUnclaimed')),
    layer: Layer.effect(TargetWatches, TargetWatches.make).pipe(
        Layer.provideMerge(
            Layer.effectDiscard(
                Effect.gen(function* () {
                    const [client, catalog, server] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server]);
                    yield* server.persist(TargetState.Current.key, TargetState.Current, TargetState);
                    const bundles = yield* catalog.byBundle;
                    yield* server.events({
                        stream: client.instances.changes.pipe(
                            Stream.mapAccum(
                                () => Option.none<Instances>(),
                                (previous, current) => {
                                    const before = Option.getOrElse(previous, () => new Instances({ rows: [] }));
                                    const appeared = current.running.filter(({ instance }) => !before.isRunning(instance));
                                    const disappeared = before.running.filter(({ instance }) => !current.isRunning(instance));
                                    return [Option.some(current), Option.isSome(previous) && appeared.length + disappeared.length === 0 ? [] : [{ current, appeared, disappeared, isFirst: Option.isNone(previous) }]] as const;
                                },
                            ),
                        ),
                        route: ({ current, isFirst, ...listing }, context) => {
                            const state = Context.get(context, TargetState.Current);
                            const lost = isFirst ? HashMap.toEntries(state.known).filter(([instance]) => !current.isRunning(instance)) : [];
                            const next = state.without(lost.map(([instance]) => instance)).listed(listing);
                            const events = lost.map(([instance, bundle]) => ({ application: Option.match(Record.get(bundles, bundle), { onNone: () => bundle, onSome: Struct.get('name') }), instance, change: { _tag: 'gone' } }));
                            return Equal.equals(next, state) ? Option.none() : Option.some({ state: Context.add(context, TargetState.Current, next), ...(Array.isReadonlyArrayNonEmpty(events) && { notice: { event: events } }) });
                        },
                    });
                }),
            ),
        ),
    ),
    current: Effect.gen(function* () {
        const [catalog, client, handle, watches] = yield* Effect.all([ApplicationCatalog, AutomationClient, ServerHandle, TargetWatches]);
        const [state, instances, listed] = yield* Effect.all([handle.get(TargetState.Current), client.instances.get, catalog.byBundle]);
        const found = Option.flatMap(state.target, ({ bundle, instance }) => Option.all({ row: Record.get(listed, bundle), seen: Option.filter(instances.get(instance), Instance.isAlive) }));
        const last = Option.flatMap(Option.firstSomeOf([Option.map(state.target, Struct.get('bundle')), state.named]), (bundle) => Record.get(listed, bundle));
        const { row, seen } = yield* Effect.fromOption(found, () =>
            Option.match(last, {
                onNone: () => {
                    const present = instances.rows.filter((each) => hasPresence(each.state)).flatMap(({ url }) => Option.toArray(Record.get(listed, url.href)));
                    const names = Array.dedupe(present.filter(({ drivenBy }) => Option.isNone(drivenBy)).map(Struct.get('name')));
                    return AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', ...(Array.isReadonlyArrayNonEmpty(names) && { showing: names }) }, 'handle');
                },
                onSome: (application) => {
                    const [matched] = state.matching(instances, application).matched;
                    const status = matched?.state._tag === 'failed' ? matched.state.failure.message : (matched?.state._tag ?? 'not running');
                    return AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', status }, application.name);
                },
            }),
        );
        const live = isWatched(seen) ? seen : { ...(yield* watches.reply(seen.instance)), state: seen.state };
        yield* lease([InstanceLease.cases.using.make({ instance: live.instance })]);
        return new ApplicationInterface({ row, live });
    }),
    set: Effect.fnUntraced(function* ({ row, instance }: { readonly row: Application; readonly instance: Instance['instance'] }) {
        const [client, handle] = yield* Effect.all([AutomationClient, ServerHandle]);
        const before = yield* handle.get(TargetState.Current);
        const { href } = row.url;
        yield* change((state) => state.with({ target: Option.some({ bundle: href, instance }), named: Option.some(href), attached: HashSet.add(state.attached, href), seen: HashMap.set(state.seen, instance, href), opened: HashSet.add(state.opened, instance) }));
        return yield* Effect.onError(client.watch({ instance, mode: 'active' }), () => change(({ leases }) => new TargetState({ ...before, leases })));
    }),
    ends: Effect.gen(function* () {
        const [client, state, bundles] = yield* Effect.all([AutomationClient, ServerHandle.use((handle) => handle.get(TargetState.Current)), ApplicationCatalog.use(Struct.get('byBundle'))]);
        const named = Option.flatMap(state.target, ({ bundle, instance }) => Option.map(Record.get(bundles, bundle), ({ name }) => interrupted(client, name, instance)));
        return Option.getOrElse(named, () => Stream.never);
    }),
    condition: Effect.fnUntraced(function* (instances: readonly Instance['instance'][], isTroubled: boolean = false) {
        const [client, { pressure }] = yield* Effect.all([AutomationClient, Host]);
        const [listed, session] = yield* Effect.all([client.instances.get, client.session]);
        const isUnderPressure = isTroubled || instances.some((instance) => Option.exists(listed.get(instance), ({ state }) => state._tag !== 'running' || state.status._tag !== 'responding'));
        const pressureRead = yield* isUnderPressure ? pressure.pipe(AutomationError.toResult, Effect.asSome) : Effect.succeedNone;
        return { ...session.pipe(Option.filter(Predicate.not(Equal.equals(AutomationRpcs.LoginSession.make({})))), Option.bindTo('session'), Option.getOrUndefined), ...pressureRead.pipe(Option.bindTo('pressure'), Option.getOrUndefined) };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target };
