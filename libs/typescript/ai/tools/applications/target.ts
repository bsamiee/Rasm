import { fileURLToPath } from 'node:url';
import { Report } from '@rasm/agent-report';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Cause, Context, Data, Effect, Equal, Equivalence, FiberMap, Function, HashMap, HashSet, Layer, Number, Option, PubSub, Record, Result, Schema, SchemaGetter, Stream, String, Struct, SubscriptionRef } from 'effect';
import type { Tool } from 'effect/ai';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Target = State;
type Listed = Effect.Success<ApplicationCatalog['Service']['entries']>[number];
type Unwatched = Effect.Error<ReturnType<AutomationClient['Service']['watch']>> | Cause.NoSuchElementError;
type Hold = Data.TaggedEnum<{
    Using: Pick<Instance, 'instance'>;
    Launching: Pick<Instance, 'instance'> & Pick<Listed, 'name'>;
    Quitting: Pick<Instance, 'instance'>;
}>;

// --- [MODELS] --------------------------------------------------------------------------

const Hold = Data.taggedEnum<Hold>();
const Stored = Schema.Struct({
    held: Schema.OptionFromOptionalKey(Schema.Struct({ bundle: Schema.String, instance: Instance.fields.instance })),
    named: Schema.OptionFromOptionalKey(Schema.String),
    attached: Schema.Array(Schema.String),
    seen: Schema.Array(Schema.Struct({ instance: Instance.fields.instance, bundle: Schema.String })),
    opened: Instance.fields.instance.pipe(Schema.Array),
});
class State extends Data.Class<{
    readonly held: Option.Option<{ readonly bundle: string; readonly instance: Instance['instance'] }>;
    readonly named: Option.Option<string>;
    readonly attached: HashSet.HashSet<string>;
    readonly seen: HashMap.HashMap<Instance['instance'], string>;
    readonly holds: readonly Hold[];
    readonly opened: HashSet.HashSet<Instance['instance']>;
}> {
    get holding() {
        return HashSet.fromIterable([...Option.toArray(this.held), ...this.holds].map(({ instance }) => instance));
    }
    targets(instance: Instance['instance']) {
        return Option.exists(this.held, (held) => held.instance === instance);
    }
    attaches({ instance, url }: { readonly instance: Instance['instance']; readonly url?: URL | undefined }) {
        return HashSet.has(this.holding, instance) || (url !== undefined && HashSet.has(this.attached, url.href));
    }
    quitting(instance: Instance['instance']) {
        return this.holds.some(Equal.equals(Hold.Quitting({ instance })));
    }
    see(rows: readonly Instance[]) {
        return HashMap.fromIterable(
            Record.values(Instance.running(rows))
                .filter((row) => this.attaches(row))
                .map((row) => [row.instance, row.url.href] as const),
        );
    }
    matching(rows: readonly Instance[]) {
        return Instance.forApplication(rows, (each) => this.attaches(each));
    }
    without(gone: Iterable<Instance['instance']>) {
        const left = HashSet.fromIterable(gone);
        const ended = Option.filter(this.held, ({ instance }) => HashSet.has(left, instance));
        return new State({
            held: Option.isSome(ended) ? Option.none() : this.held,
            named: Option.orElse(Option.map(ended, Struct.get('bundle')), () => this.named),
            attached: this.attached,
            seen: HashMap.removeMany(this.seen, left),
            holds: this.holds.filter(({ instance }) => !HashSet.has(left, instance)),
            opened: HashSet.difference(this.opened, left),
        });
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

const Key = Context.Reference<State>('@rasm/application-tools/target/Target', {
    defaultValue: () => new State({ held: Option.none(), named: Option.none(), attached: HashSet.empty(), seen: HashMap.empty(), holds: [], opened: HashSet.empty() }),
});
class Watches extends Context.Service<Watches, (instance: Instance['instance']) => Effect.Effect<typeof Instance.Watched.Type, Unwatched>>()('@rasm/application-tools/target/Watches') {
    static readonly layer: Layer.Layer<Watches, never, AutomationClient | ApplicationCatalog | Server> = Layer.effect(
        Watches,
        Effect.gen(function* () {
            const [server, catalog, served] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server]);
            yield* served.persist(
                Key.key,
                Key,
                Stored.pipe(
                    Schema.decodeTo(Schema.instanceOf(State), {
                        decode: SchemaGetter.transform(
                            ({ held, named, attached, seen, opened }: typeof Stored.Type) => new State({ held, named, attached: HashSet.fromIterable(attached), seen: HashMap.fromIterable(seen.map(({ instance, bundle }) => [instance, bundle] as const)), holds: [], opened: HashSet.fromIterable(opened) }),
                        ),
                        encode: SchemaGetter.transform(({ held, named, attached, seen, opened }: State) => ({
                            held,
                            named,
                            attached: Iterator.from(attached).toArray(),
                            seen: Iterator.from(seen)
                                .map(([instance, bundle]) => ({ instance, bundle }))
                                .toArray(),
                            opened: Iterator.from(opened).toArray(),
                        })),
                    }),
                ),
            );
            const [restored, rows, bundles] = yield* Effect.all([Stream.runHead(served.states(Key)), SubscriptionRef.get(server.running), catalog.byBundle]);
            const running = Instance.running(rows);
            const gone = Option.getOrElse(restored, Array.empty<State>)
                .flatMap(({ held, seen }) => [...Option.toArray(held).map(({ instance, bundle }) => [instance, bundle] as const), ...seen])
                .filter(([instance]) => !Record.has(running, instance));
            yield* served.events({
                stream: Stream.make(HashMap.fromIterable(gone)),
                route: (left, state) => {
                    const target = Context.get(state, Key);
                    const ended = HashMap.filter(HashMap.union(target.seen, HashMap.fromIterable(Option.toArray(target.held).map(({ instance, bundle }) => [instance, bundle] as const))), (_, instance) => HashMap.has(left, instance));
                    const lines = Iterator.from(ended)
                        .map(([, bundle]) => ({ head: [Option.match(Record.get(bundles, bundle), { onNone: () => path(new URL(bundle)), onSome: Struct.get('name') }), Instance.State.cases.exited.fields._tag.schema.literal], facts: ['during server restart'] }))
                        .toArray();
                    return Array.isReadonlyArrayEmpty(lines) ? Option.none() : Option.some({ notice: { text: new Report({ rows: lines }).render(), push: true }, state: Context.add(state, Key, target.without(HashMap.keys(ended))) });
                },
            });
            yield* served.events({
                stream: SubscriptionRef.changes(server.running).pipe(Stream.changesWith(Equivalence.mapInput(Equal.asEquivalence<HashSet.HashSet<string>>(), (listed: readonly Instance[]) => HashSet.fromIterable(Record.keys(Instance.running(listed)))))),
                route: (listed, state) => {
                    const target = Context.get(state, Key);
                    const seen = target.see(listed);
                    return Equal.equals(seen, target.seen) ? Option.none() : Option.some({ state: Context.add(state, Key, new State({ ...target, seen })) });
                },
            });
            const [plan, replies, attempts, failed, fibers] = yield* Effect.all([
                SubscriptionRef.make<{
                    readonly connection: number;
                    readonly rows: ReturnType<typeof Instance.running>;
                    readonly modes: HashMap.HashMap<Instance['instance'], typeof Instance.ObservationMode.Type>;
                    readonly attempts: HashMap.HashMap<Instance['instance'], number>;
                }>({ connection: 0, rows: {}, modes: HashMap.empty(), attempts: HashMap.empty() }),
                SubscriptionRef.make(HashMap.empty<Instance['instance'], { readonly mode: typeof Instance.ObservationMode.Type; readonly attempt: number; readonly read: Result.Result<typeof Instance.Watched.Type, Unwatched> }>()),
                SubscriptionRef.make(HashMap.empty<Instance['instance'], number>()),
                PubSub.unbounded<{ readonly row: Instance; readonly failure: Unwatched }>(),
                FiberMap.make<Instance['instance']>(),
            ]);
            yield* served.events({
                stream: Stream.fromPubSub(failed),
                route: ({ row, failure }, state) => Option.liftPredicate({ notice: { text: new Report({ rows: [{ head: [row.name ?? row.identifier, 'not watched'], facts: [failure.message] }] }).render(), push: true } }, () => Context.get(state, Key).attaches(row)),
            });
            const watch = (row: Instance, mode: typeof Instance.ObservationMode.Type, attempt: number) =>
                Effect.result(server.watch({ instance: row.instance, mode })).pipe(
                    Effect.tap((read) => SubscriptionRef.update(replies, HashMap.set(row.instance, { mode, attempt, read }))),
                    Effect.tap(Result.match({ onSuccess: () => Effect.void, onFailure: (failure) => PubSub.publish(failed, { row, failure }) })),
                );
            const release = (instance: Instance['instance']) => server.release({ instance }).pipe(Effect.ignore({ log: 'Warn', message: `${instance}: release failed, observed until exit` }), Effect.andThen(SubscriptionRef.update(replies, HashMap.remove(instance))));
            const follow = (instance: Instance['instance']) =>
                SubscriptionRef.changes(plan).pipe(
                    Stream.takeWhile(({ rows: listed }) => Record.has(listed, instance)),
                    Stream.map(({ connection, rows: listed, modes, attempts: counts }) => Option.zipWith(HashMap.get(modes, instance), Record.get(listed, instance), (mode, row) => ({ connection, mode, attempt: attemptOf(counts, instance), row }))),
                    Stream.dropWhile(Option.isNone),
                    Stream.changesWith(Option.makeEquivalence(Equivalence.mapInput(Equivalence.Struct({ connection: Equivalence.Number, mode: Equivalence.String, attempt: Equivalence.Number }), Struct.pick(['connection', 'mode', 'attempt'])))),
                    Stream.runForEach(Option.match({ onNone: () => release(instance), onSome: ({ row, mode, attempt }) => watch(row, mode, attempt) })),
                    Effect.ensuring(Effect.all([SubscriptionRef.update(replies, HashMap.remove(instance)), SubscriptionRef.update(attempts, HashMap.remove(instance))], { discard: true })),
                );
            yield* Stream.zipLatestAll(served.states(Key), SubscriptionRef.changes(server.running), server.connected, SubscriptionRef.changes(attempts)).pipe(
                Stream.runForEach(([targets, listed, connection, counts]) => {
                    const modes = modesOf(targets, listed);
                    return SubscriptionRef.set(plan, { connection, rows: Instance.running(listed), modes, attempts: counts }).pipe(Effect.andThen(Effect.forEach(HashMap.keys(modes), (instance) => FiberMap.run(fibers, instance, { onlyIfMissing: true })(follow(instance)), { discard: true })));
                }),
                Effect.forkScoped,
            );
            return (instance) =>
                Effect.gen(function* () {
                    const cached = HashMap.get(yield* SubscriptionRef.get(replies), instance);
                    const wanted = Option.exists(cached, ({ mode, read }) => mode === 'active' && Result.isFailure(read))
                        ? yield* SubscriptionRef.modify(attempts, (counts) => {
                              const next = attemptOf(counts, instance) + 1;
                              return [next, HashMap.set(counts, instance, next)] as const;
                          })
                        : 0;
                    return yield* Stream.zipLatest(SubscriptionRef.changes(replies), SubscriptionRef.changes(server.running)).pipe(
                        Stream.map(([held, listed]) => ({
                            reply: Option.filter(HashMap.get(held, instance), isWantedReply(wanted)),
                            listed: Record.has(Instance.byInstance(listed), instance),
                            alive: Record.has(Instance.running(listed), instance),
                        })),
                        Stream.dropWhile(({ reply, listed }) => Option.isNone(reply) && !listed),
                        Stream.filterMap(({ reply, alive }): Result.Result<Result.Result<typeof Instance.Watched.Type, Unwatched>, void> =>
                            Option.match(reply, {
                                onSome: ({ read }) => Result.succeed(read),
                                onNone: () => (alive ? Result.failVoid : new Cause.NoSuchElementError(`instance ${instance} ended before its watch`).pipe(Result.fail, Result.succeed)),
                            }),
                        ),
                        Stream.runHead,
                        Effect.flatMap(Option.match({ onNone: () => Effect.fail(new Cause.NoSuchElementError(`watch of ${instance} ended`)), onSome: Effect.fromResult })),
                    );
                });
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const attemptOf = (counts: HashMap.HashMap<Instance['instance'], number>, instance: Instance['instance']) => Option.getOrElse(HashMap.get(counts, instance), () => 0);
const isWantedReply =
    (wanted: number) =>
    ({ mode, attempt }: { readonly mode: typeof Instance.ObservationMode.Type; readonly attempt: number }) =>
        mode === 'active' && attempt >= wanted;
const modesOf = (targets: readonly State[], listed: readonly Instance[]) =>
    HashMap.fromIterable(
        Record.values(Instance.running(listed))
            .filter((row) => targets.some((target) => target.attaches(row)))
            .map((row) => [row.instance, targets.some((target) => HashSet.has(target.holding, row.instance)) ? 'active' : 'passive'] as const),
    );
const retarget = (change: (target: State) => Partial<Pick<State, 'held' | 'named' | 'attached' | 'seen' | 'holds' | 'opened'>>) => Server.Handle.use((handle) => handle.update(Key, (target) => new State({ ...target, ...change(target) })));
const attach = <E, R>(lookup: (catalog: ApplicationCatalog['Service']) => (given: string, prefer?: HashSet.HashSet<string>) => Effect.Effect<Listed, E, R>) =>
    Effect.fnUntraced(function* (given: string) {
        const [catalog, handle, server] = yield* Effect.all([ApplicationCatalog, Server.Handle, AutomationClient]);
        const { attached } = yield* handle.get(Key);
        const row = yield* lookup(catalog)(given, attached);
        const listed = yield* SubscriptionRef.get(server.running);
        yield* retarget((target) => {
            const next = Option.isNone(row.drivenBy) ? HashSet.add(target.attached, row.url.href) : target.attached;
            return { named: Option.some(row.url.href), attached: next, seen: new State({ ...target, attached: next }).see(listed) };
        });
        return row;
    });
const open = (application: string, given: Omit<Tool.ParametersEncoded<typeof Tools.applications>, 'action' | 'application'> = {}) => Report.toolCall(Tools.applications, { action: 'open', application, ...given });
const reportStanding = (name: string) => (found: Option.Option<Instance>) => {
    const lines: readonly Report['rows'][number][] = Option.match(Option.map(found, Struct.get('state')), {
        onNone: () => [{ head: [name, 'not running'] }],
        onSome: Instance.State.match({
            exited: ({ _tag }) => [{ head: [name, _tag], call: open(name) }],
            failed: Array.empty<Report['rows'][number]>,
            running: ({ status, windows }) => [
                ...windows.filter(Struct.get('prompting')).map(({ kind = 'window', title }) => ({ head: [name, 'prompting', String.noCase()(kind), ...Array.fromNullishOr(title).map(Report.quoted)] })),
                ...Instance.State.Status.matchOrElse(status, { unresponsive: (standing) => [{ head: [name, standing._tag], facts: Instance.State.Status.facts(standing) }] }, Array.empty<Report['rows'][number]>),
            ],
        }),
    });
    return Array.isReadonlyArrayEmpty(lines) ? Result.failVoid : Result.succeed(new Report({ rows: lines }).render());
};
const track = (running: AutomationClient['Service']['running'], instance: Instance['instance'], name: string, quitting = false) =>
    SubscriptionRef.changes(running).pipe(
        Stream.map((rows) => Record.get(Instance.byInstance(rows), instance)),
        Stream.dropWhile(Option.isNone),
        Stream.takeWhile((found) => !quitting || Option.exists(found, Instance.isRunning)),
        Stream.filterMap(reportStanding(name)),
    );
const set = Effect.fnUntraced(function* ({ row, instance }: { readonly row: Listed; readonly instance: Instance['instance'] }) {
    const [watched, handle] = yield* Effect.all([Watches, Server.Handle]);
    const before = yield* handle.get(Key);
    yield* retarget(({ attached, seen, opened }) => ({ held: Option.some({ bundle: row.url.href, instance }), named: Option.some(row.url.href), attached: HashSet.add(attached, row.url.href), seen: HashMap.set(seen, instance, row.url.href), opened: HashSet.add(opened, instance) }));
    return yield* Effect.onError(watched(instance), () => retarget(() => Struct.pick(before, ['held', 'named', 'attached', 'seen', 'opened'])));
});
const hold = Effect.fnUntraced(function* (taken: readonly Hold[]) {
    const [{ running }, { returnEarly }] = yield* Effect.all([AutomationClient, ToolCall]);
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
    const early = taken.flatMap(
        Hold.$match({
            Using: Array.empty<ReturnType<typeof track>>,
            Launching: ({ instance, name }) => [track(running, instance, name)],
            Quitting: ({ instance }) => Option.toArray(Record.get(rows, instance)).map((each) => track(running, instance, each.name ?? each.identifier, true)),
        }),
    );
    yield* Array.match(early, { onEmpty: () => Effect.void, onNonEmpty: (streams) => returnEarly(Stream.mergeAll(streams, { concurrency: 'unbounded' })) });
});
const current = Effect.gen(function* () {
    const [catalog, { running }, handle] = yield* Effect.all([ApplicationCatalog, AutomationClient, Server.Handle]);
    const [target, rows, listed] = yield* Effect.all([handle.get(Key), SubscriptionRef.get(running), catalog.byBundle]);
    const { held, named } = target;
    const found = Option.flatMap(held, ({ bundle, instance }) => Option.zipWith(Record.get(listed, bundle), Record.get(Instance.running(rows), instance), (row, seen) => ({ row, seen })));
    const aimed = yield* Effect.fromOption(found, () => {
        const last = Option.flatMap(
            Option.orElse(Option.map(held, Struct.get('bundle')), () => named),
            (bundle) => Record.get(listed, bundle),
        );
        const matched = Option.flatMap(last, Function.flow(target.matching(rows), Struct.get('matched'), Array.head));
        const standing = Option.match(Option.map(matched, Struct.get('state')), {
            onNone: () => 'not running',
            onSome: Instance.State.matchOrElse({ failed: ({ failure }) => failure.message }, ({ _tag }) => _tag),
        });
        const own = Record.filter(listed, ({ drivenBy }) => Option.isNone(drivenBy));
        const shown = rows.filter(({ state }) => Instance.State.matchOrElse(state, { running: ({ windows, statusItems }) => windows.some(Struct.get('presented')) || Option.exists(Option.flatMap(Option.fromUndefinedOr(statusItems), Result.getSuccess), Number.isGreaterThan(0)) }, Function.constFalse));
        const [shownNames, rest] = Array.splitAt(Array.dedupe(shown.flatMap(({ url }) => Option.toArray(Record.get(own, url.href))).map(Struct.get('name'))), 5);
        const names = Array.isReadonlyArrayEmpty(rest) ? shownNames : [...shownNames, Report.format.count(rest.length, { other: 'more' })];
        const report = Option.match(last, {
            onNone: () => new Report({ rows: [{ head: ['no target'], call: open('<name>') }, ...(Array.isReadonlyArrayEmpty(names) ? [] : [{ head: ['showing'], value: Report.format.list(names) }])] }),
            onSome: ({ name }) => new Report({ rows: [{ head: ['no target'], facts: [`${name} ${standing}`] }], next: open(name) }),
        });
        return new Cause.NoSuchElementError(report.render());
    });
    const live = Schema.is(Instance.Watched)(aimed.seen)
        ? aimed.seen
        : yield* Effect.flatMap(
              Effect.serviceOption(Watches),
              Option.match({
                  onSome: (watched) => watched(aimed.seen.instance),
                  onNone: () =>
                      SubscriptionRef.changes(running).pipe(
                          Stream.map((latest) => Record.get(Instance.running(latest), aimed.seen.instance)),
                          Stream.takeWhile(Option.isSome),
                          Stream.filterMap((present) => Result.fromOption(Option.filter(present, Schema.is(Instance.Watched)), Function.constVoid)),
                          Stream.runHead,
                          Effect.flatMap((watched) => Effect.fromOption(watched, () => new Cause.NoSuchElementError(`instance ${aimed.seen.instance} ended before its watch`))),
                      ),
              }),
          );
    yield* hold([Hold.Using({ instance: live.instance })]);
    return { row: aimed.row, live };
});
const blocking = (name: string, find: (rows: readonly Instance[]) => Option.Option<Instance>) => Effect.map(AutomationClient, ({ running }) => SubscriptionRef.changes(running).pipe(Stream.map(find), Stream.filterMap(reportStanding(name))));
const ends = Effect.flatMap(Effect.all([Server.Handle.use((handle) => handle.get(Key)), ApplicationCatalog.use(Struct.get('byBundle'))]), ([{ held }, bundles]) =>
    Option.match(
        Option.flatMap(held, ({ bundle, instance }) => Option.map(Record.get(bundles, bundle), ({ name }) => ({ name, instance }))),
        { onNone: () => Effect.succeed(Stream.never), onSome: ({ name, instance }) => blocking(name, (rows) => Record.get(Instance.byInstance(rows), instance)) },
    ),
);
const path = (url: string | URL) =>
    Result.getOrElse(
        Result.try(() => fileURLToPath(url)),
        () => (typeof url === 'string' ? url : url.href),
    );
const Target = Object.assign(Key, { layer: Watches.layer, Hold, current, find: attach((catalog) => catalog.find), resolve: attach((catalog) => catalog.resolve), set, hold, ends, blocking, open, path });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target };
