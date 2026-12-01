import { Call, Report, Row } from '@rasm/agent-report';
import { Format } from '@rasm/format';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Entry, Installed } from '@rasm/macos-automation/application/installed';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Handle, Handles } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/toolkit';
import { Array, Cause, Context, Data, Effect, Equal, Equivalence, Function, HashMap, HashSet, Layer, Number, Option, Predicate, RcMap, Record, Ref, Result, Schema, SchemaGetter, Semaphore, Stream, String, Struct, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Target = State;
type Hold = Data.TaggedEnum<{
    Using: Pick<Instance, 'instance'>;
    Launching: Pick<Instance, 'instance'> & Pick<Entry, 'name'>;
    Quitting: Pick<Instance, 'instance'>;
}>;

// --- [MODELS] --------------------------------------------------------------------------

const Hold = Data.taggedEnum<Hold>();
const Stored = Schema.Struct({
    held: Schema.OptionFromOptionalKey(Schema.Struct({ url: Installation.fields.url, instance: Instance.fields.instance, language: Schema.String })),
    named: Schema.OptionFromOptionalKey(Installation.fields.url),
    attached: Installation.fields.url.pipe(Schema.Array, Schema.OptionFromOptionalKey),
    opened: Instance.fields.instance.pipe(Schema.Array, Schema.OptionFromOptionalKey),
});
class State extends Data.Class<{
    readonly held: Option.Option<{ readonly row: Entry; readonly instance: Instance['instance']; readonly language: string }>;
    readonly named: Option.Option<Entry>;
    readonly attached: Record.ReadonlyRecord<string, Entry>;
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
        return HashSet.has(this.holding, instance) || (url !== undefined && Record.has(this.attached, url.href));
    }
    quitting(instance: Instance['instance']) {
        return this.holds.some(Equal.equals(Hold.Quitting({ instance })));
    }
    without(gone: Iterable<Instance['instance']>) {
        const left = HashSet.fromIterable(gone);
        const ended = Option.filter(this.held, ({ instance }) => HashSet.has(left, instance));
        return new State({
            held: Option.isSome(ended) ? Option.none() : this.held,
            named: Option.orElse(Option.map(ended, Struct.get('row')), () => this.named),
            attached: this.attached,
            holds: this.holds.filter(({ instance }) => !HashSet.has(left, instance)),
            opened: HashSet.difference(this.opened, left),
        });
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

const Key = Context.Reference<State>('@rasm/application-tools/target/Target', { defaultValue: () => new State({ held: Option.none(), named: Option.none(), attached: {}, holds: [], opened: HashSet.empty() }) });
class Watches extends Context.Service<Watches, (instance: Instance['instance']) => <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E, R>>()('@rasm/application-tools/target/Watches') {
    static readonly layer: Layer.Layer<Watches, never, AutomationClient | Installed | Handles> = Layer.effect(
        Watches,
        Effect.gen(function* () {
            const [server, installed, served, turns] = yield* Effect.all([AutomationClient, Installed, Handles, RcMap.make({ lookup: (_: Instance['instance']) => Semaphore.make(1) })]);
            const turn =
                (instance: Instance['instance']) =>
                <A, E, R>(effect: Effect.Effect<A, E, R>) =>
                    Effect.scoped(Effect.flatMap(RcMap.get(turns, instance), (held) => held.withPermit(effect)));
            const entryAt = ({ href }: URL) => Effect.tapError(installed.find(href), (cause) => Effect.logWarning(`Application bundle ${href} is unread, the restored handle forgets it`, cause));
            yield* served.persist(
                '@rasm/application-tools/target/Target',
                Key,
                Stored.pipe(
                    Schema.decodeTo(Schema.instanceOf(State), {
                        decode: SchemaGetter.transformEffect(
                            Effect.fnUntraced(function* ({ held, named, attached, opened }: typeof Stored.Type) {
                                const [row, last, rows] = yield* Effect.all([
                                    held.pipe(
                                        Effect.fromOption,
                                        Effect.flatMap(({ url }) => entryAt(url)),
                                        Effect.option,
                                    ),
                                    named.pipe(Effect.fromOption, Effect.flatMap(entryAt), Effect.option),
                                    Effect.filterMapEffect(Option.getOrElse(attached, Array.empty<URL>), (url) => Effect.result(entryAt(url))),
                                ]);
                                return new State({
                                    held: Option.zipWith(row, held, (entry, { instance, language }) => ({ row: entry, instance, language })),
                                    named: last,
                                    attached: Entry.byBundle(rows),
                                    holds: [],
                                    opened: HashSet.fromIterable(Option.getOrElse(opened, Array.empty<Instance['instance']>)),
                                });
                            }),
                        ),
                        encode: SchemaGetter.transform(({ held, named, attached, opened }: State) => ({
                            held: Option.map(held, ({ row, instance, language }) => ({ url: row.url, instance, language })),
                            named: Option.map(named, Struct.get('url')),
                            attached: Option.some(Record.values(attached).map(Struct.get('url'))),
                            opened: Option.some(Iterator.from(opened).toArray()),
                        })),
                    }),
                ),
            );
            const [restored, rows] = yield* Effect.all([Stream.runHead(served.states(Key)), SubscriptionRef.get(server.running)]);
            const gone = Option.getOrElse(restored, Array.empty<State>)
                .flatMap(({ held }) => Option.toArray(held))
                .filter(({ instance }) => !Record.has(Instance.running(rows), instance));
            yield* served.events({
                stream: Stream.fromIterable(gone),
                route: ({ row, instance }, state) => {
                    const target = Context.get(state, Key);
                    const line = new Row({ head: [row.name, Instance.State.cases.exited.fields._tag.schema.literal], facts: ['during server restart'] });
                    return target.targets(instance) ? Option.some({ notice: { text: Report.text(new Report({ rows: [line] })), push: true }, state: Context.add(state, Key, target.without([instance])) }) : Option.none();
                },
            });
            const latest = yield* Ref.make(HashMap.empty<Instance['instance'], typeof Instance.Depth.Type>());
            yield* Stream.zipLatestAll(served.states(Key), SubscriptionRef.changes(server.running), server.connected).pipe(
                Stream.map(([targets, listed, connection]) => ({ connection, depths: depths(targets, listed) })),
                Stream.tap(({ depths: wanted }) => Ref.set(latest, wanted)),
                Stream.runFoldEffect(
                    () => ({ connection: 0, depths: HashMap.empty<Instance['instance'], typeof Instance.Depth.Type>() }),
                    Effect.fnUntraced(function* (before, now) {
                        const changed = HashMap.filter(now.depths, (depth, instance) => now.connection !== before.connection || !Equal.equals(HashMap.get(before.depths, instance), Option.some(depth)));
                        const left = Iterator.from(HashMap.keys(before.depths)).filter((instance) => !HashMap.has(now.depths, instance));
                        yield* Effect.forEach(changed, ([instance, depth]) => turn(instance)(Effect.ignore(server.watch({ instance, depth }), { log: 'Warn', message: `Watch of ${instance} at ${depth} depth failed` })), { concurrency: 'unbounded', discard: true });
                        yield* Effect.forEach(left.toArray(), (instance) => turn(instance)(Effect.when(server.release({ instance }), Effect.map(Ref.get(latest), Predicate.not(HashMap.has(instance))))), { concurrency: 'unbounded', discard: true }).pipe(
                            Effect.ignore({ log: 'Warn', message: 'Watch release failed, the Watch stays until its instance exits' }),
                        );
                        return now;
                    }),
                ),
                Effect.forkScoped,
            );
            return turn;
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const retarget = (change: (target: State) => Partial<Pick<State, 'held' | 'named' | 'attached' | 'holds' | 'opened'>>) => Handle.use((handle) => handle.update(Key, (target) => new State({ ...target, ...change(target) })));
const attach =
    <E, R>(lookup: (installed: Installed['Service']) => (given: string) => Effect.Effect<Entry, E, R>) =>
    (given: string) =>
        Effect.tap(
            Installed.use((installed) => lookup(installed)(given)),
            (row) => retarget(({ attached }) => ({ named: Option.some(row), attached: Option.isNone(row.claim) ? Record.set(attached, row.url.href, row) : attached })),
        );
const depths = (targets: readonly State[], listed: readonly Instance[]) =>
    HashMap.fromIterable(
        Record.values(Instance.running(listed))
            .filter((row) => targets.some((target) => target.attaches(row)))
            .map((row) => [row.instance, targets.some((target) => HashSet.has(target.holding, row.instance)) ? 'driven' : 'attended'] as const),
    );
const open = (application: string) => new Call({ tool: 'applications', given: { action: 'open', application } });
const reportStanding = (name: string) => (found: Option.Option<Instance>) => {
    const lines = Option.match(Option.map(found, Struct.get('state')), {
        onNone: () => [new Row({ head: [name, 'not running'] })],
        onSome: Instance.State.match({
            exited: ({ _tag }) => [new Row({ head: [name, _tag], call: open(name) })],
            failed: Array.empty<Row>,
            running: ({ status, windows }) => [
                ...windows.filter(Struct.get('asking')).map(({ kind = 'window', title }) => new Row({ head: [name, 'asking', String.noCase()(kind), ...Array.fromNullishOr(title).map(Format.quoted)] })),
                ...Instance.State.Status.matchOrElse(status, { unresponsive: (standing) => [new Row({ head: [name, standing._tag], facts: Instance.State.Status.facts(standing) })] }, Array.empty<Row>),
            ],
        }),
    });
    return Array.isReadonlyArrayEmpty(lines) ? Result.failVoid : Result.succeed(Report.text(new Report({ rows: lines })));
};
const track = (running: AutomationClient['Service']['running'], instance: Instance['instance'], name: string, quitting = false) =>
    SubscriptionRef.changes(running).pipe(
        Stream.map((rows) => Record.get(Instance.byInstance(rows), instance)),
        Stream.dropWhile(Option.isNone),
        Stream.takeWhile((found) => !quitting || Option.exists(found, ({ state }) => !Instance.State.isAnyOf(['exited'])(state))),
        Stream.filterMap(reportStanding(name)),
    );
const set = Effect.fnUntraced(function* ({ row, instance }: { readonly row: Entry; readonly instance: Instance['instance'] }) {
    const [server, turn] = yield* Effect.all([AutomationClient, Watches]);
    return yield* turn(instance)(Effect.tap(server.watch({ instance, depth: 'driven' }), ({ language }) => retarget(({ attached, opened }) => ({ held: Option.some({ row, instance, language }), named: Option.some(row), attached: Record.set(attached, row.url.href, row), opened: HashSet.add(opened, instance) }))));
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
    const [installed, { running }, handle] = yield* Effect.all([Installed, AutomationClient, Handle]);
    const [target, rows, entries] = yield* Effect.all([handle.get(Key), SubscriptionRef.get(running), SubscriptionRef.get(installed.entries)]);
    const { held, named } = target;
    const found = Option.flatMap(held, ({ row, instance, language }) => Option.map(Record.get(Instance.running(rows), instance), (seen): { readonly row: Entry; readonly live: typeof Instance.Watched.Type } => ({ row, live: { ...seen, language } })));
    const aimed = yield* Effect.fromOption(found, () => {
        const last = Option.orElse(Option.map(held, Struct.get('row')), () => named);
        const matched = Option.flatMap(last, (application) => Array.head(Entry.instancesOf(rows, target)(application).matched));
        const standing = Option.match(Option.map(matched, Struct.get('state')), {
            onNone: () => 'not running',
            onSome: Instance.State.matchOrElse({ failed: ({ failure }) => failure.message }, ({ _tag }) => _tag),
        });
        const driven = Record.filter(Entry.byBundle(entries), ({ claim }) => Option.isNone(claim));
        const shown = rows.filter(({ state }) => Instance.State.matchOrElse(state, { running: ({ windows, statusItems }) => windows.some(Struct.get('presented')) || Option.exists(Option.flatMap(Option.fromUndefinedOr(statusItems), Result.getSuccess), Number.isGreaterThan(0)) }, Function.constFalse));
        const [listed, rest] = Array.splitAt(Array.dedupe(shown.flatMap(({ url }) => Option.toArray(Record.get(driven, url.href))).map(Struct.get('name'))), 5);
        const names = Array.isReadonlyArrayEmpty(rest) ? listed : [...listed, Report.format.count(rest.length, { other: 'more' })];
        const report = Option.match(last, {
            onNone: () => new Report({ rows: [new Row({ head: ['no target'], call: open('<name>') }), ...(Array.isReadonlyArrayEmpty(names) ? [] : [new Row({ head: ['showing'], value: Report.format.list(names) })])] }),
            onSome: ({ name }) => new Report({ rows: [new Row({ head: ['no target'], facts: [`${name} ${standing}`] })], next: open(name) }),
        });
        return new Cause.NoSuchElementError(Report.text(report));
    });
    yield* hold([Hold.Using({ instance: aimed.live.instance })]);
    return aimed;
});
const blocking = (name: string, find: (rows: readonly Instance[]) => Option.Option<Instance>) => Effect.map(AutomationClient, ({ running }) => SubscriptionRef.changes(running).pipe(Stream.map(find), Stream.filterMap(reportStanding(name))));
const ends = Effect.flatMap(
    Handle.use((handle) => handle.get(Key)),
    ({ held }) => Option.match(held, { onNone: () => Effect.succeed(Stream.never), onSome: ({ row, instance }) => blocking(row.name, (rows) => Record.get(Instance.byInstance(rows), instance)) }),
);
const Target = Object.assign(Key, { layer: Watches.layer, Hold, current, find: attach((installed) => installed.find), resolve: attach((installed) => installed.resolve), set, hold, ends, blocking, open });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target };
