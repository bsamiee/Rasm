import { Call, Report, Row } from '@rasm/agent-report';
import { Format } from '@rasm/format';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Entry, Installed } from '@rasm/macos-automation/application/installed';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationServer } from '@rasm/macos-automation/client';
import { ApplicationFailure } from '@rasm/macos-automation/failure';
import { Handle, Handles } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/toolkit';
import { Array, Cause, Context, Data, Effect, Equal, Equivalence, Function, HashSet, Layer, Number, Option, Predicate, RcMap, Record, Result, Schema, SchemaGetter, Semaphore, Sink, Stream, String, Struct, SubscriptionRef } from 'effect';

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
    opened: Instance.fields.instance.pipe(Schema.Array, Schema.OptionFromOptionalKey),
});
class State extends Data.Class<{
    readonly held: Option.Option<{ readonly row: Entry; readonly instance: Instance['instance']; readonly language: string }>;
    readonly named: Option.Option<Entry>;
    readonly holds: readonly Hold[];
    readonly opened: HashSet.HashSet<Instance['instance']>;
}> {
    get followed() {
        return HashSet.fromIterable([...Option.toArray(this.held), ...this.holds].map(({ instance }) => instance));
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
            holds: this.holds.filter(({ instance }) => !HashSet.has(left, instance)),
            opened: HashSet.difference(this.opened, left),
        });
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

const Key = Context.Reference<State>('@rasm/application-tools/target/Target', { defaultValue: () => new State({ held: Option.none(), named: Option.none(), holds: [], opened: HashSet.empty() }) });
class Watches extends Context.Service<Watches, (instance: Instance['instance']) => <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E, R>>()('@rasm/application-tools/target/Watches') {
    static readonly layer: Layer.Layer<Watches, never, AutomationServer | Installed | Handles> = Layer.effect(
        Watches,
        Effect.gen(function* () {
            const [server, installed, served, turns] = yield* Effect.all([AutomationServer, Installed, Handles, RcMap.make({ lookup: (_: Instance['instance']) => Semaphore.make(1) })]);
            const turn =
                (instance: Instance['instance']) =>
                <A, E, R>(effect: Effect.Effect<A, E, R>) =>
                    Effect.scoped(Effect.flatMap(RcMap.get(turns, instance), (held) => held.withPermit(effect)));
            const followed = Stream.map(served.states(Key), (states) => states.reduce((all, target) => HashSet.union(all, target.followed), HashSet.empty<Instance['instance']>()));
            const following = Effect.map(Stream.runHead(followed), Option.getOrElse(HashSet.empty<Instance['instance']>));
            const entryAt = ({ href }: URL) => Effect.tapError(installed.find(href), (cause) => Effect.logWarning(`Application bundle ${href} is unread, the restored handle forgets it`, cause));
            yield* served.persist(
                '@rasm/application-tools/target/Target',
                Key,
                Stored.pipe(
                    Schema.decodeTo(Schema.instanceOf(State), {
                        decode: SchemaGetter.transformEffect(
                            Effect.fnUntraced(function* ({ held, named, opened }: typeof Stored.Type) {
                                const [row, last] = yield* Effect.all([
                                    held.pipe(
                                        Effect.fromOption,
                                        Effect.flatMap(({ url }) => entryAt(url)),
                                        Effect.option,
                                    ),
                                    named.pipe(Effect.fromOption, Effect.flatMap(entryAt), Effect.option),
                                ]);
                                return new State({
                                    held: Option.zipWith(row, held, (entry, { instance, language }) => ({ row: entry, instance, language })),
                                    named: last,
                                    holds: [],
                                    opened: HashSet.fromIterable(Option.getOrElse(opened, Array.empty<Instance['instance']>)),
                                });
                            }),
                        ),
                        encode: SchemaGetter.transform(({ held, named, opened }: State) => ({
                            held: Option.map(held, ({ row, instance, language }) => ({ url: row.url, instance, language })),
                            named: Option.map(named, Struct.get('url')),
                            opened: Option.some(Iterator.from(opened).toArray()),
                        })),
                    }),
                ),
            );
            const [restored, rows, [, reconnected]] = yield* Effect.all([Stream.runHead(served.states(Key)), SubscriptionRef.get(server.running), Stream.peel(server.connected, Sink.head())]);
            const gone = Option.getOrElse(restored, Array.empty<State>)
                .flatMap(({ held }) => Option.toArray(held))
                .filter(({ instance }) => !Record.has(Instance.running(rows), instance));
            const watch = Effect.fnUntraced(function* () {
                const live = Instance.running(yield* SubscriptionRef.get(server.running));
                yield* Effect.forEach(
                    HashSet.filter(yield* following, (instance) => Record.has(live, instance)),
                    (instance) => turn(instance)(Effect.ignore(server.watch({ instance }), { log: 'Warn', message: `Watch of ${instance} failed to restore` })),
                    { concurrency: 'unbounded', discard: true },
                );
            });
            yield* watch();
            yield* Effect.forkScoped(Stream.runForEach(reconnected, watch));
            yield* served.events({
                stream: Stream.fromIterable(gone),
                route: ({ row, instance }, state) => {
                    const target = Context.get(state, Key);
                    const line = new Row({ head: [row.name, Instance.State.cases.exited.fields._tag.schema.literal], facts: ['during server restart'] });
                    return HashSet.has(target.followed, instance) ? Option.some({ text: Report.text(new Report({ rows: [line] })), push: true, state: Context.add(state, Key, target.without([instance])) }) : Option.none();
                },
            });
            yield* followed.pipe(
                Stream.changes,
                Stream.runFoldEffect(
                    HashSet.empty<Instance['instance']>,
                    Effect.fnUntraced(function* (kept: HashSet.HashSet<Instance['instance']>, seen: HashSet.HashSet<Instance['instance']>) {
                        const now = yield* following;
                        yield* Effect.forEach(HashSet.difference(HashSet.union(kept, seen), now), (instance) => turn(instance)(Effect.when(server.release({ instance }), Effect.map(following, Predicate.not(HashSet.has(instance))))), { concurrency: 'unbounded', discard: true }).pipe(
                            Effect.ignoreCause({ log: 'Warn', message: 'Watch release failed, the Watch stays until its instance exits' }),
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

const retarget = (change: (target: State) => Partial<Pick<State, 'held' | 'named' | 'holds' | 'opened'>>) => Handle.use((handle) => handle.update(Key, (target) => new State({ ...target, ...change(target) })));
const remember =
    <E, R>(lookup: (installed: Installed['Service']) => (given: string) => Effect.Effect<Entry, E, R>) =>
    (given: string) =>
        Effect.tap(
            Installed.use((installed) => lookup(installed)(given)),
            (row) => retarget(() => ({ named: Option.some(row) })),
        );
const open = (application: string) => new Call({ tool: 'applications', given: { action: 'open', application } });
const diagnose = (name: string) => (found: Option.Option<Instance>) => {
    const lines = Option.match(Option.map(found, Struct.get('state')), {
        onNone: () => [new Row({ head: [name, 'not running'] })],
        onSome: Instance.State.match({
            exited: ({ _tag }) => [new Row({ head: [name, _tag], call: open(name) })],
            failed: Array.empty<Row>,
            running: ({ status, windows }) => [
                ...windows.filter(Struct.get('asking')).map(({ kind = 'window', title }) => new Row({ head: [name, 'asking', String.noCase()(kind), ...Array.fromNullishOr(title).map(Format.quoted)] })),
                ...Instance.State.Status.matchOrElse(status, { unresponsive: ({ _tag, thread }) => [new Row({ head: [name, _tag], facts: [`main thread ${thread}`] })] }, Array.empty<Row>),
            ],
        }),
    });
    return Array.isReadonlyArrayEmpty(lines) ? Result.failVoid : Result.succeed(Report.text(new Report({ rows: lines })));
};
const track = (running: AutomationServer['Service']['running'], instance: Instance['instance'], name: string, quitting = false) =>
    SubscriptionRef.changes(running).pipe(
        Stream.map((rows) => Record.get(Instance.byInstance(rows), instance)),
        Stream.dropWhile(Option.isNone),
        Stream.takeWhile((found) => !quitting || Option.exists(found, ({ state }) => !Instance.State.isAnyOf(['exited'])(state))),
        Stream.filterMap(diagnose(name)),
        Stream.map(Effect.succeed),
    );
const set = Effect.fnUntraced(function* ({ row, instance }: { readonly row: Entry; readonly instance: Instance['instance'] }) {
    const [server, turn] = yield* Effect.all([AutomationServer, Watches]);
    return yield* turn(instance)(Effect.tap(server.watch({ instance }), ({ language }) => retarget(({ opened }) => ({ held: Option.some({ row, instance, language }), named: Option.some(row), opened: HashSet.add(opened, instance) }))));
});
const hold = Effect.fnUntraced(function* (taken: readonly Hold[]) {
    const [{ running }, { returnEarly }] = yield* Effect.all([AutomationServer, ToolCall]);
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
    const [installed, { running }, handle] = yield* Effect.all([Installed, AutomationServer, Handle]);
    const [{ held, named, followed }, rows, entries] = yield* Effect.all([handle.get(Key), SubscriptionRef.get(running), SubscriptionRef.get(installed.entries)]);
    const found = Option.flatMap(held, ({ row, instance, language }) => Option.map(Record.get(Instance.running(rows), instance), (seen) => ({ row, live: Instance.Watched.make({ ...seen, language }) })));
    const aimed = yield* Effect.fromOption(found, () => {
        const last = Option.orElse(Option.map(held, Struct.get('row')), () => named);
        const meant = Option.flatMap(last, (application) => Array.head(Entry.instancesOf(rows, followed)(application).meant));
        const standing = Option.match(Option.map(meant, Struct.get('state')), {
            onNone: () => 'not running',
            onSome: Instance.State.matchOrElse({ failed: ({ reason, subject, values }) => ApplicationFailure.of(reason, subject, values).message }, ({ _tag }) => _tag),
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
const ends = Effect.gen(function* () {
    const [{ held }, { running }] = yield* Effect.all([Handle.use((handle) => handle.get(Key)), AutomationServer]);
    return Option.match(held, { onNone: () => Stream.never, onSome: ({ row, instance }) => track(running, instance, row.name) });
});
const blocking = ({ name, ...row }: Pick<Entry, 'url' | 'name'>) => Effect.map(AutomationServer, ({ running }) => SubscriptionRef.changes(running).pipe(Stream.map(Array.findFirst(Instance.runs(row))), Stream.filterMap(diagnose(name)), Stream.map(Effect.succeed)));
const Target = Object.assign(Key, { layer: Watches.layer, Hold, current, find: remember((installed) => installed.find), resolve: remember((installed) => installed.resolve), set, hold, ends, blocking, open });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target };
