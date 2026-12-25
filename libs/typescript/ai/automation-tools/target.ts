import { Host } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { omitDefault } from '@rasm/macos-automation/omit-default';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server, ServerHandle } from '@rasm/mcp/server';
import { Array, Context, Data, Effect, Equal, Equivalence, FiberMap, Function, HashMap, HashSet, Layer, Number, Option, Predicate, PubSub, Record, Result, Schema, SchemaGetter, Stream, Struct, SubscriptionRef } from 'effect';
import { AutomationToolsError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Effect.Success<ApplicationCatalog['Service']['entries']>[number];
type Unwatched = Effect.Error<ReturnType<AutomationClient['Service']['watch']>> | AutomationToolsError;
type Hold = Data.TaggedEnum<{ Using: Pick<Instance, 'instance'>; Launching: Pick<Instance, 'instance'> & Pick<Listed, 'name'>; Quitting: Pick<Instance, 'instance'> }>;

const Hold = Data.taggedEnum<Hold>();
const InstanceBundle = Schema.Struct({ instance: Instance.fields.instance, bundle: Schema.String });
class Stored extends Schema.Opaque<Stored>()(
    Schema.Struct({
        held: Schema.OptionFromOptionalKey(Schema.Struct({ bundle: Schema.String, instance: Instance.fields.instance })),
        named: Schema.OptionFromOptionalKey(Schema.String),
        attached: Schema.Array(Schema.String),
        seen: Schema.Array(InstanceBundle),
        departed: omitDefault(Schema.Array(InstanceBundle), []),
        opened: Instance.fields.instance.pipe(Schema.Array),
    }),
) {}
class TargetState extends Data.Class<{
    readonly held: Option.Option<{ readonly bundle: string; readonly instance: Instance['instance'] }>;
    readonly named: Option.Option<string>;
    readonly attached: HashSet.HashSet<string>;
    readonly seen: HashMap.HashMap<Instance['instance'], string>;
    readonly departed: HashMap.HashMap<Instance['instance'], string>;
    readonly holds: readonly Hold[];
    readonly opened: HashSet.HashSet<Instance['instance']>;
}> {
    get known() {
        return HashMap.union(this.seen, HashMap.fromIterable(Option.toArray(this.held).map(({ instance, bundle }) => [instance, bundle] as const)));
    }
    get holding() {
        return HashSet.fromIterable([...Option.toArray(this.held), ...this.holds].map(({ instance }) => instance));
    }
    targets(instance: Instance['instance']) {
        return Option.exists(this.held, (held) => held.instance === instance);
    }
    attaches({ instance, url }: { readonly instance: Instance['instance']; readonly url?: URL | undefined }) {
        return HashSet.has(this.holding, instance) || Option.exists(Option.firstSomeOf([Option.fromUndefinedOr(url?.href), HashMap.get(this.seen, instance), HashMap.get(this.departed, instance)]), (bundle) => HashSet.has(this.attached, bundle));
    }
    quitting(instance: Instance['instance']) {
        return this.holds.some(Equal.equals(Hold.Quitting({ instance })));
    }
    bundleOf(given: string) {
        return Option.flatMap(decodeInstance(given), (instance) => Option.firstSomeOf([HashMap.get(this.known, instance), HashMap.get(this.departed, instance)]));
    }
    settle(seen: HashMap.HashMap<Instance['instance'], string>) {
        return { seen, departed: HashMap.union(this.departed, this.known).pipe(HashMap.filter((_, instance) => !HashMap.has(seen, instance))) };
    }
    withSeen(rows: readonly Instance[]) {
        return this.settle(
            HashMap.fromIterable(
                Record.values(Instance.running(rows))
                    .filter((row) => this.attaches(row))
                    .map((row) => [row.instance, row.url.href] as const),
            ),
        );
    }
    matching(rows: readonly Instance[]) {
        return Instance.forApplication(rows, (each) => this.attaches(each));
    }
    without(gone: Iterable<Instance['instance']>) {
        const left = HashSet.fromIterable(gone);
        const ended = Option.filter(this.held, ({ instance }) => HashSet.has(left, instance));
        return new TargetState({
            held: Option.isSome(ended) ? Option.none() : this.held,
            named: Option.firstSomeOf([Option.map(ended, Struct.get('bundle')), this.named]),
            attached: this.attached,
            ...this.settle(HashMap.removeMany(this.seen, left)),
            holds: this.holds.filter(({ instance }) => !HashSet.has(left, instance)),
            opened: HashSet.difference(this.opened, left),
        });
    }
}

const Key = Context.Reference<TargetState>('@rasm/automation-tools/target/Target', { defaultValue: () => new TargetState({ held: Option.none(), named: Option.none(), attached: HashSet.empty(), seen: HashMap.empty(), departed: HashMap.empty(), holds: [], opened: HashSet.empty() }) });
class TargetWatches extends Context.Service<TargetWatches, (instance: Instance['instance']) => Effect.Effect<typeof Instance.Watched.Type, Unwatched>>()('@rasm/automation-tools/target/TargetWatches') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CODECS]

const encodeEnded = Schema.encodeEffect(Schema.toCodecJson(Schema.Struct({ application: Schema.String, container: Schema.optionalKey(InstanceEvent.fields.change.cases.prompting.fields.container), state: Schema.optionalKey(Instance.State) })));
const decodeInstance = Schema.decodeOption(Instance.fields.instance);
const isWatched = Schema.is(Instance.Watched);
const entriesOf = (held: HashMap.HashMap<Instance['instance'], string>) => Array.fromIterable(held).map(([instance, bundle]) => ({ instance, bundle }));
const fromEntries = (listed: readonly (typeof InstanceBundle.Type)[]) => HashMap.fromIterable(listed.map(({ instance, bundle }) => [instance, bundle] as const));

// --- [ATTACHMENT]

const retarget = (change: (target: TargetState) => Partial<Pick<TargetState, 'held' | 'named' | 'attached' | 'seen' | 'departed' | 'holds' | 'opened'>>) => ServerHandle.use((handle) => handle.update(Key, (target) => new TargetState({ ...target, ...change(target) })));
const attach = <E, R>(lookup: (catalog: ApplicationCatalog['Service']) => (given: string, prefer?: HashSet.HashSet<string>) => Effect.Effect<Listed, E, R>) =>
    Effect.fnUntraced(function* (given: string) {
        const [catalog, handle, server] = yield* Effect.all([ApplicationCatalog, ServerHandle, AutomationClient]);
        const current = yield* handle.get(Key);
        const row = yield* lookup(catalog)(
            Option.getOrElse(current.bundleOf(given), () => given),
            current.attached,
        );
        const listed = yield* SubscriptionRef.get(server.running);
        yield* retarget((target) => {
            const next = Option.isNone(row.drivenBy) ? HashSet.add(target.attached, row.url.href) : target.attached;
            return { named: Option.some(row.url.href), attached: next, ...new TargetState({ ...target, attached: next }).withSeen(listed) };
        });
        return row;
    });

// --- [OBSERVATION]

const attemptOf = (counts: HashMap.HashMap<Instance['instance'], number>, instance: Instance['instance']) => HashMap.get(counts, instance).pipe(Option.getOrElse(() => 0));
const ended =
    (application: string) =>
    <E, R>(found: Stream.Stream<Option.Option<Instance>, E, R>) =>
        found.pipe(
            Stream.filter(Option.match({ onNone: Function.constTrue, onSome: ({ state }) => Instance.State.matchOrElse(state, { running: ({ status, windows }) => windows.some(Struct.get('prompting')) || Instance.State.Status.isAnyOf(['unresponsive'])(status), failed: Function.constFalse }, Function.constTrue) })),
            Stream.mapEffect((standing) => encodeEnded({ application, ...Option.match(standing, { onNone: () => ({}), onSome: Struct.pick(['state']) }) }).pipe(Effect.orDie)),
        );
const prompted = ({ changes, running }: AutomationClient['Service'], application: string, instance: Instance['instance']) =>
    changes.pipe(
        Stream.filterMap((event) => (event.instance === instance && InstanceEvent.fields.change.guards.prompting(event.change) ? Result.succeed(event.change.container) : Result.failVoid)),
        Stream.mapEffect((container) =>
            SubscriptionRef.get(running).pipe(
                Effect.flatMap((rows) => encodeEnded({ application, container, ...Record.getSomes({ state: Option.map(Record.get(Instance.byInstance(rows), instance), Struct.get('state')) }) })),
                Effect.orDie,
            ),
        ),
    );

const hold = Effect.fnUntraced(function* (taken: readonly Hold[]) {
    const [server, { returnEarly }] = yield* Effect.all([AutomationClient, ToolCall]);
    const { running } = server;
    const rows = Instance.byInstance(yield* SubscriptionRef.get(running));
    const release = Effect.gen(function* () {
        const live = Instance.running(yield* SubscriptionRef.get(running));
        const released = taken.filter((each) => !Hold.$is('Quitting')(each) || Record.has(live, each.instance));
        yield* retarget(({ holds }) => ({ holds: Array.differenceWith(Equivalence.strictEqual<Hold>())(holds, released) }));
    });
    yield* Effect.acquireRelease(
        retarget(({ holds }) => ({ holds: [...holds, ...taken] })),
        () => release,
    );
    const track = ({ instance, name }: { readonly instance: Instance['instance']; readonly name: string }, quitting: boolean) =>
        running.pipe(
            SubscriptionRef.changes,
            Stream.map((listed) => Record.get(Instance.byInstance(listed), instance)),
            Stream.dropWhile(Option.isNone),
            Stream.takeWhile((found) => !quitting || Option.exists(found, Instance.isAlive)),
            ended(name),
            Stream.merge(prompted(server, name, instance)),
        );
    const early = taken.flatMap(Hold.$match({ Using: Array.empty<ReturnType<typeof track>>, Launching: (launching) => [track(launching, false)], Quitting: ({ instance }) => Option.toArray(Record.get(rows, instance)).map((each) => track({ instance, name: each.name ?? each.identifier }, true)) }));
    yield* Option.liftPredicate(early, Array.isReadonlyArrayNonEmpty).pipe(
        Option.map((streams) => returnEarly(Stream.mergeAll(streams, { concurrency: 'unbounded' }))),
        Effect.transposeOption,
    );
});

const blocking = (name: string, find: (rows: readonly Instance[]) => Option.Option<Instance>) => Effect.map(AutomationClient, ({ running }) => SubscriptionRef.changes(running).pipe(Stream.map(find), ended(name)));

// --- [SELECTION]

const Target = Object.assign(Key, {
    layer: Effect.gen(function* () {
        const [server, catalog, served] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server]);
        yield* served.persist(
            Key.key,
            Key,
            Stored.pipe(
                Schema.decodeTo(Schema.instanceOf(TargetState), {
                    decode: SchemaGetter.transform(({ held, named, attached, seen, departed, opened }: Stored) => new TargetState({ held, named, attached: HashSet.fromIterable(attached), seen: fromEntries(seen), departed: fromEntries(departed), holds: [], opened: HashSet.fromIterable(opened) })),
                    encode: SchemaGetter.transform(({ held, named, attached, seen, departed, opened }: TargetState) => ({ held, named, attached: Array.fromIterable(attached), seen: entriesOf(seen), departed: entriesOf(departed), opened: Array.fromIterable(opened) })),
                }),
            ),
        );
        const [restored, rows, bundles] = yield* Effect.all([Stream.runHead(served.states(Key)), SubscriptionRef.get(server.running), catalog.byBundle]);
        const running = Instance.running(rows);
        const gone = Option.getOrElse(restored, Array.empty<TargetState>)
            .flatMap(({ known }) => Array.fromIterable(known))
            .filter(([instance]) => !Record.has(running, instance));
        yield* served.events({
            stream: Stream.make(HashMap.fromIterable(gone)),
            route: (left, state) => {
                const target = Context.get(state, Key);
                const lost = HashMap.filter(target.known, (_, instance) => HashMap.has(left, instance));
                const events = Array.fromIterable(lost).map(([instance, bundle]) => ({ application: Option.match(Record.get(bundles, bundle), { onNone: () => bundle, onSome: Struct.get('name') }), instance, change: { _tag: 'gone' } }));
                return Array.isReadonlyArrayEmpty(events) ? Option.none() : Option.some({ notice: { event: events }, state: Context.add(state, Key, target.without(HashMap.keys(lost))) });
            },
        });
        yield* served.events({
            stream: SubscriptionRef.changes(server.running).pipe(
                Stream.mapAccum(
                    () => ({ previous: running, seeded: false }),
                    ({ previous, seeded }, listed) => {
                        const current = Instance.running(listed);
                        const appeared = Record.values(current).filter(({ instance }) => !seeded || !Record.has(previous, instance));
                        const disappeared = HashSet.fromIterable(
                            Record.values(previous)
                                .filter(({ instance }) => !Record.has(current, instance))
                                .map(Struct.get('instance')),
                        );
                        return [{ previous: current, seeded: true }, Array.isReadonlyArrayEmpty(appeared) && HashSet.size(disappeared) === 0 ? [] : [{ appeared, disappeared }]] as const;
                    },
                ),
            ),
            route: ({ appeared, disappeared }, state) => {
                const target = Context.get(state, Key);
                const { seen, departed } = target.settle(target.seen.pipe(HashMap.removeMany(disappeared), HashMap.union(HashMap.fromIterable(appeared.filter((row) => target.attaches(row)).map((row) => [row.instance, row.url.href] as const)))));
                return Equal.equals(seen, target.seen) && Equal.equals(departed, target.departed) ? Option.none() : Option.some({ state: Context.add(state, Key, new TargetState({ ...target, seen, departed })) });
            },
        });
        const [plan, replies, attempts, failed, fibers] = yield* Effect.all([
            SubscriptionRef.make<{ readonly connection: number; readonly rows: ReturnType<typeof Instance.running>; readonly modes: HashMap.HashMap<Instance['instance'], typeof Instance.ObservationMode.Type>; readonly attempts: HashMap.HashMap<Instance['instance'], number> }>({
                connection: 0,
                rows: {},
                modes: HashMap.empty(),
                attempts: HashMap.empty(),
            }),
            SubscriptionRef.make(HashMap.empty<Instance['instance'], { readonly mode: typeof Instance.ObservationMode.Type; readonly attempt: number; readonly read: Result.Result<typeof Instance.Watched.Type, Unwatched> }>()),
            SubscriptionRef.make(HashMap.empty<Instance['instance'], number>()),
            PubSub.unbounded<{ readonly row: Instance; readonly failure: Unwatched }>(),
            FiberMap.make<Instance['instance']>(),
        ]);
        yield* served.events({
            stream: Stream.fromPubSub(failed),
            route: ({ row, failure }, state) => (Context.get(state, Key).attaches(row) ? Option.some({ notice: { event: { application: row.name ?? row.identifier, instance: row.instance, change: { _tag: 'unwatched', failure: failure.message } } } }) : Option.none()),
        });
        yield* Stream.zipLatestAll(served.states(Key), SubscriptionRef.changes(server.running), server.connected, SubscriptionRef.changes(attempts)).pipe(
            Stream.runForEach(([targets, listed, connection, counts]) => {
                const modes = HashMap.fromIterable(
                    Record.values(Instance.running(listed))
                        .filter((row) => targets.some((target) => target.attaches(row)))
                        .map((row) => [row.instance, targets.some((target) => HashSet.has(target.holding, row.instance)) ? 'active' : 'passive'] as const),
                );
                return SubscriptionRef.set(plan, { connection, rows: Instance.running(listed), modes, attempts: counts }).pipe(
                    Effect.andThen(
                        Effect.forEach(
                            modes,
                            ([instance]) =>
                                plan.pipe(
                                    SubscriptionRef.changes,
                                    Stream.takeWhile(({ rows: held }) => Record.has(held, instance)),
                                    Stream.map(({ connection: at, rows: held, modes: wanted, attempts: tried }) => Option.all({ mode: HashMap.get(wanted, instance), row: Record.get(held, instance) }).pipe(Option.map(Struct.assign({ connection: at, attempt: attemptOf(tried, instance) })))),
                                    Stream.dropWhile(Option.isNone),
                                    Stream.changesWith(Option.makeEquivalence(Equivalence.mapInput(Equivalence.Struct({ connection: Equivalence.Number, mode: Equivalence.String, attempt: Equivalence.Number }), Struct.pick(['connection', 'mode', 'attempt'])))),
                                    Stream.runForEach(
                                        Option.match({
                                            onNone: () => server.release({ instance }).pipe(Effect.ignore({ log: 'Warn', message: `${instance}: release failed, observed until exit` }), Effect.andThen(SubscriptionRef.update(replies, HashMap.remove(instance)))),
                                            onSome: ({ row, mode, attempt }) =>
                                                server.watch({ instance: row.instance, mode }).pipe(
                                                    Effect.result,
                                                    Effect.tap((read) => SubscriptionRef.update(replies, (held) => HashMap.set(held, row.instance, { mode, attempt, read }))),
                                                    Effect.flatMap(Effect.fromResult),
                                                    Effect.catch((error) => PubSub.publish(failed, { row, failure: error }).pipe(Effect.asVoid)),
                                                ),
                                        }),
                                    ),
                                    Effect.ensuring(Effect.all([SubscriptionRef.update(replies, HashMap.remove(instance)), SubscriptionRef.update(attempts, HashMap.remove(instance))], { discard: true })),
                                    FiberMap.run(fibers, instance, { onlyIfMissing: true }),
                                ),
                            { discard: true },
                        ),
                    ),
                );
            }),
            Effect.forkScoped,
        );
        return (instance: Instance['instance']) =>
            Effect.gen(function* () {
                const cached = HashMap.get(yield* SubscriptionRef.get(replies), instance);
                const wanted = Option.exists(cached, ({ mode, read }) => mode === 'active' && Result.isFailure(read))
                    ? yield* SubscriptionRef.modify(attempts, (counts) => {
                          const next = attemptOf(counts, instance) + 1;
                          return [next, HashMap.set(counts, instance, next)] as const;
                      })
                    : 0;
                return yield* Stream.zipLatestAll(SubscriptionRef.changes(replies), SubscriptionRef.changes(server.running)).pipe(
                    Stream.map(([held, listed]) => ({
                        reply: held.pipe(
                            HashMap.get(instance),
                            Option.filter(({ mode, attempt }) => mode === 'active' && attempt >= wanted),
                        ),
                        listed: Record.has(Instance.byInstance(listed), instance),
                        alive: Record.has(Instance.running(listed), instance),
                    })),
                    Stream.dropWhile(({ reply, listed }) => Option.isNone(reply) && !listed),
                    Stream.filterMap(({ reply, alive }): Result.Result<Result.Result<typeof Instance.Watched.Type, Unwatched>, void> =>
                        Option.match(reply, { onSome: ({ read }) => Result.succeed(read), onNone: () => (alive ? Result.failVoid : AutomationToolsError.of({ _tag: 'WatchEnded', beforeReady: true }, instance).pipe(Result.fail, Result.succeed)) }),
                    ),
                    Stream.runHead,
                    Effect.flatMap(Option.match({ onNone: () => Effect.fail(AutomationToolsError.of({ _tag: 'WatchEnded', beforeReady: false }, instance)), onSome: Effect.fromResult })),
                );
            });
    }).pipe(Layer.effect(TargetWatches)),
    Hold,
    current: Effect.gen(function* () {
        const [catalog, { running }, handle] = yield* Effect.all([ApplicationCatalog, AutomationClient, ServerHandle]);
        const [target, rows, listed] = yield* Effect.all([handle.get(Key), SubscriptionRef.get(running), catalog.byBundle]);
        const { held, named } = target;
        const found = Option.flatMap(held, ({ bundle, instance }) => Option.zipWith(Record.get(listed, bundle), Record.get(Instance.running(rows), instance), (row, seen) => ({ row, seen })));
        const aimed = yield* Effect.fromOption(found, () => {
            const last = Option.flatMap(Option.firstSomeOf([Option.map(held, Struct.get('bundle')), named]), (bundle) => Record.get(listed, bundle));
            const matched = Option.flatMap(last, Function.flow(target.matching(rows), Struct.get('matched'), Array.head));
            const standing = Option.match(matched, { onNone: () => 'not running', onSome: ({ state }) => Instance.State.matchOrElse(state, { failed: ({ failure }) => failure.message }, ({ _tag }) => _tag) });
            const own = Record.filter(listed, ({ drivenBy }) => Option.isNone(drivenBy));
            const shown = rows.filter(({ state }) => Instance.State.matchOrElse(state, { running: ({ windows, statusItems }) => windows.some(Struct.get('presented')) || Option.fromUndefinedOr(statusItems).pipe(Option.flatMap(Result.getSuccess), Option.exists(Number.isGreaterThan(0))) }, Function.constFalse));
            const names = Array.dedupe(shown.flatMap(({ url }) => Option.toArray(Record.get(own, url.href))).map(Struct.get('name')));
            return Option.match(last, {
                onNone: () => AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', ...(Array.isReadonlyArrayNonEmpty(names) && { showing: names }) }, 'handle'),
                onSome: ({ name }) => AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', status: standing }, name),
            });
        });
        const live = isWatched(aimed.seen)
            ? aimed.seen
            : yield* Option.match(yield* Effect.serviceOption(TargetWatches), {
                  onSome: (watched) => Effect.map(watched(aimed.seen.instance), (reply) => ({ ...reply, state: aimed.seen.state })),
                  onNone: () =>
                      SubscriptionRef.changes(running).pipe(
                          Stream.map((latest) => Record.get(Instance.running(latest), aimed.seen.instance)),
                          Stream.takeWhile(Option.isSome),
                          Stream.filterMap((present) => present.pipe(Option.filter(isWatched), Result.fromOption(Function.constVoid))),
                          Stream.runHead,
                          Effect.flatMap((watched) => Effect.fromOption(watched, () => AutomationToolsError.of({ _tag: 'WatchEnded', beforeReady: true }, aimed.seen.instance))),
                      ),
              });
        yield* hold([Hold.Using({ instance: live.instance })]);
        return { row: aimed.row, live };
    }),
    find: attach((catalog) => catalog.find),
    resolve: attach((catalog) => catalog.resolve),
    set: Effect.fnUntraced(function* ({ row, instance }: { readonly row: Listed; readonly instance: Instance['instance'] }) {
        const [server, handle] = yield* Effect.all([AutomationClient, ServerHandle]);
        const before = yield* handle.get(Key);
        yield* retarget((target) => ({ held: Option.some({ bundle: row.url.href, instance }), named: Option.some(row.url.href), attached: HashSet.add(target.attached, row.url.href), ...target.settle(HashMap.set(target.seen, instance, row.url.href)), opened: HashSet.add(target.opened, instance) }));
        return yield* Effect.onError(server.watch({ instance, mode: 'active' }), () => retarget(() => Struct.pick(before, ['held', 'named', 'attached', 'seen', 'departed', 'opened'])));
    }),
    hold,
    ends: Effect.flatMap(Effect.all([ServerHandle.use((handle) => handle.get(Key)), ApplicationCatalog.use(Struct.get('byBundle'))]), ([{ held }, bundles]) =>
        Option.flatMap(held, ({ bundle, instance }) => Option.map(Record.get(bundles, bundle), ({ name }) => ({ name, instance }))).pipe(
            Option.match({
                onNone: () => Effect.succeed(Stream.never),
                onSome: ({ name, instance }) =>
                    Effect.zipWith(
                        blocking(name, (rows) => Record.get(Instance.byInstance(rows), instance)),
                        Effect.map(AutomationClient, (server) => prompted(server, name, instance)),
                        (state, dialog) => Stream.merge(state, dialog),
                    ),
            }),
        ),
    ),
    blocking,
    condition: Effect.fnUntraced(function* (instances: readonly Instance['instance'][], troubled: boolean = false) {
        const [{ session, running }, { pressure }] = yield* Effect.all([AutomationClient, Host]);
        const listed = Instance.byInstance(yield* SubscriptionRef.get(running));
        const strained = troubled || instances.some((instance) => Record.get(listed, instance).pipe(Option.exists(({ state }) => Instance.State.matchOrElse(state, { running: ({ status }) => !Instance.State.Status.isAnyOf(['responding'])(status) }, Function.constTrue))));
        const [screen, strain] = yield* Effect.all([session, strained ? Effect.asSome(pressure.pipe(Effect.mapError(AutomationError.normalize), Effect.result)) : Effect.succeedNone]);
        return { ...screen.pipe(Option.filter(Predicate.not(Equal.equals(AutomationRpcs.Session.make({})))), Option.match({ onNone: () => ({}), onSome: (read) => ({ session: read }) })), ...Option.match(strain, { onNone: () => ({}), onSome: (read) => ({ pressure: read }) }) };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target, TargetState, TargetWatches };
