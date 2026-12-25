import { Host } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server, ServerHandle } from '@rasm/mcp/server';
import { Array, Context, Effect, Equal, Equivalence, Function, HashMap, HashSet, Layer, Number, Option, Predicate, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { AutomationToolsError } from '#/errors';
import { ApplicationInterface } from '#/handle/application-interface';
import { TargetState } from '#/handle/target-state';
import { TargetWatches } from '#/handle/target-watches';

// --- [TYPES] ---------------------------------------------------------------------------

type Application = typeof ApplicationCatalog.Application.Type;
type Hold = TargetState['holds'][number];

const { Hold } = TargetState;

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEnd = Schema.encodeEffect(Schema.toCodecJson(Schema.Struct({ application: Schema.String, container: Schema.optionalKey(InstanceEvent.fields.change.cases.prompting.fields.container), state: Schema.optionalKey(Instance.State) })));
const isWatched = Schema.is(Instance.Watched);
const isInterrupting = Instance.State.matchOrElse({ running: ({ status, windows }) => windows.some(Struct.get('prompting')) || status._tag === 'unresponsive', failed: Function.constFalse }, Function.constTrue);
const hasPresence = Instance.State.matchOrElse({ running: ({ windows, statusItems }) => windows.some(Struct.get('presented')) || Option.exists(Option.flatMap(Option.fromUndefinedOr(statusItems), Result.getSuccess), Number.isGreaterThan(0)) }, Function.constFalse);

const change = (step: (target: TargetState) => TargetState) => ServerHandle.use((handle) => handle.update(TargetState.Handle, step));

const attach = <E, R>(lookup: (catalog: ApplicationCatalog['Service']) => (given: string, prefer?: HashSet.HashSet<string>) => Effect.Effect<Application, E, R>) =>
    Effect.fnUntraced(function* (given: string) {
        const [catalog, handle, { running }] = yield* Effect.all([ApplicationCatalog, ServerHandle, AutomationClient]);
        const current = yield* handle.get(TargetState.Handle);
        const row = yield* lookup(catalog)(
            Option.getOrElse(current.bundleOf(given), () => given),
            current.attached,
        );
        const listed = yield* SubscriptionRef.get(running);
        yield* change((target) => {
            const named = target.with({ named: Option.some(row.url.href) });
            return Option.isNone(row.drivenBy) ? named.attach(row.url.href, listed) : named;
        });
        return row;
    });

// --- [ENDS]

const interruptions =
    (application: string) =>
    <E, R>(found: Stream.Stream<Option.Option<Instance>, E, R>) =>
        found.pipe(
            Stream.filter(Option.match({ onNone: Function.constTrue, onSome: ({ state }) => isInterrupting(state) })),
            Stream.mapEffect((standing) => Effect.orDie(encodeEnd({ application, ...Option.match(standing, { onNone: () => ({}), onSome: Struct.pick(['state']) }) }))),
        );
const prompts = ({ changes, running }: AutomationClient['Service'], application: string, instance: Instance['instance']) =>
    changes.pipe(
        Stream.filterMap((event) => (event.instance === instance && event.change._tag === 'prompting' ? Result.succeed(event.change.container) : Result.failVoid)),
        Stream.mapEffect((container) =>
            SubscriptionRef.get(running).pipe(
                Effect.flatMap((rows) => encodeEnd({ application, container, ...Record.get(Instance.byInstance(rows), instance).pipe(Option.map(Struct.pick(['state'])), Option.getOrUndefined) })),
                Effect.orDie,
            ),
        ),
    );
const blocking = (application: string, find: (rows: readonly Instance[]) => Option.Option<Instance>) => Effect.map(AutomationClient, ({ running }) => SubscriptionRef.changes(running).pipe(Stream.map(find), interruptions(application)));

const hold = Effect.fnUntraced(function* (taken: readonly Hold[]) {
    const [server, { returnEarly }] = yield* Effect.all([AutomationClient, ToolCall]);
    const { running } = server;
    const rows = Instance.byInstance(yield* SubscriptionRef.get(running));
    yield* Effect.acquireRelease(
        change((target) => target.with({ holds: [...target.holds, ...taken] })),
        Effect.fnUntraced(function* () {
            const live = Instance.running(yield* SubscriptionRef.get(running));
            const released = taken.filter((each) => each._tag !== 'Quitting' || Record.has(live, each.instance));
            yield* change((target) => target.with({ holds: Array.differenceWith(Equivalence.strictEqual<Hold>())(target.holds, released) }));
        }),
    );
    const track = (instance: Instance['instance'], application: string, isQuitting: boolean) =>
        SubscriptionRef.changes(running).pipe(
            Stream.map((listed) => Record.get(Instance.byInstance(listed), instance)),
            Stream.dropWhile(Option.isNone),
            Stream.takeWhile((found) => !isQuitting || Option.exists(found, Instance.isAlive)),
            interruptions(application),
            Stream.merge(prompts(server, application, instance)),
        );
    const early = taken.flatMap(Hold.$match({ Using: Array.empty<ReturnType<typeof track>>, Launching: ({ instance, name }) => [track(instance, name, false)], Quitting: ({ instance }) => Option.toArray(Record.get(rows, instance)).map(({ name, identifier }) => track(instance, name ?? identifier, true)) }));
    yield* Array.isReadonlyArrayNonEmpty(early) ? returnEarly(Stream.mergeAll(early, { concurrency: 'unbounded' })) : Effect.void;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Target = Object.assign(TargetState.Handle, {
    Hold,
    hold,
    blocking,
    find: attach(Struct.get('find')),
    resolve: attach(Struct.get('resolve')),
    layer: Layer.effect(TargetWatches, TargetWatches.make).pipe(
        Layer.provideMerge(
            Layer.effectDiscard(
                Effect.gen(function* () {
                    const [{ running }, catalog, served] = yield* Effect.all([AutomationClient, ApplicationCatalog, Server]);
                    yield* served.persist(TargetState.Handle.key, TargetState.Handle, TargetState.Stored);
                    const [restored, rows, bundles] = yield* Effect.all([Stream.runHead(served.states(TargetState.Handle)), SubscriptionRef.get(running), catalog.byBundle]);
                    const alive = Instance.running(rows);
                    const gone = Option.getOrElse(restored, Array.empty<TargetState>)
                        .flatMap(({ known }) => HashMap.toEntries(known))
                        .filter(([instance]) => !Record.has(alive, instance));
                    yield* served.events({
                        stream: Stream.make(new Set(gone.map(([instance]) => instance))),
                        route: (left, state) => {
                            const target = Context.get(state, TargetState.Handle);
                            const lost = HashMap.toEntries(target.known).filter(([instance]) => left.has(instance));
                            const events = lost.map(([instance, bundle]) => ({ application: Option.match(Record.get(bundles, bundle), { onNone: () => bundle, onSome: Struct.get('name') }), instance, change: { _tag: 'gone' } }));
                            return Array.isReadonlyArrayEmpty(events) ? Option.none() : Option.some({ notice: { event: events }, state: Context.add(state, TargetState.Handle, target.without(lost.map(([instance]) => instance))) });
                        },
                    });
                    yield* served.events({
                        stream: SubscriptionRef.changes(running).pipe(
                            Stream.mapAccum(
                                () => ({ previous: alive, isFirst: true }),
                                ({ previous, isFirst }, listed) => {
                                    const current = Instance.running(listed);
                                    const appeared = Record.values(current).filter(({ instance }) => isFirst || !Record.has(previous, instance));
                                    const disappeared = Record.values(previous).flatMap(({ instance }) => (Record.has(current, instance) ? [] : [instance]));
                                    return [{ previous: current, isFirst: false }, appeared.length + disappeared.length === 0 ? [] : [{ appeared, disappeared }]] as const;
                                },
                            ),
                        ),
                        route: (listed, state) => {
                            const target = Context.get(state, TargetState.Handle);
                            const next = target.listed(listed);
                            return Equal.equals(next, target) ? Option.none() : Option.some({ state: Context.add(state, TargetState.Handle, next) });
                        },
                    });
                }),
            ),
        ),
    ),
    current: Effect.gen(function* () {
        const [catalog, { running }, handle, watches] = yield* Effect.all([ApplicationCatalog, AutomationClient, ServerHandle, TargetWatches]);
        const [target, rows, listed] = yield* Effect.all([handle.get(TargetState.Handle), SubscriptionRef.get(running), catalog.byBundle]);
        const found = Option.flatMap(target.held, ({ bundle, instance }) => Option.all({ row: Record.get(listed, bundle), seen: Record.get(Instance.running(rows), instance) }));
        const last = Option.flatMap(Option.firstSomeOf([Option.map(target.held, Struct.get('bundle')), target.named]), (bundle) => Record.get(listed, bundle));
        const { row, seen } = yield* Effect.fromOption(found, () =>
            Option.match(last, {
                onNone: () => {
                    const present = rows.filter(({ state }) => hasPresence(state)).flatMap(({ url }) => Option.toArray(Record.get(listed, url.href)));
                    const names = Array.dedupe(present.filter(({ drivenBy }) => Option.isNone(drivenBy)).map(Struct.get('name')));
                    return AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', ...(Array.isReadonlyArrayNonEmpty(names) && { showing: names }) }, 'handle');
                },
                onSome: (application) => {
                    const matched = Array.head(target.matching(rows)(application).matched);
                    const status = Option.match(matched, { onNone: () => 'not running', onSome: ({ state }) => (state._tag === 'failed' ? state.failure.message : state._tag) });
                    return AutomationToolsError.of({ _tag: 'NoTarget', next: 'applications open', status }, application.name);
                },
            }),
        );
        const live = isWatched(seen) ? seen : { ...(yield* watches.reply(seen.instance)), state: seen.state };
        yield* hold([Hold.Using({ instance: live.instance })]);
        return new ApplicationInterface({ row, live });
    }),
    set: Effect.fnUntraced(function* ({ row, instance }: { readonly row: Application; readonly instance: Instance['instance'] }) {
        const [server, handle] = yield* Effect.all([AutomationClient, ServerHandle]);
        const before = yield* handle.get(TargetState.Handle);
        const { href } = row.url;
        yield* change((target) => target.with({ held: Option.some({ bundle: href, instance }), named: Option.some(href), attached: HashSet.add(target.attached, href), seen: HashMap.set(target.seen, instance, href), opened: HashSet.add(target.opened, instance) }));
        return yield* Effect.onError(server.watch({ instance, mode: 'active' }), () => change(({ holds }) => new TargetState({ ...before, holds })));
    }),
    ends: Effect.gen(function* () {
        const [server, { held }, bundles] = yield* Effect.all([AutomationClient, ServerHandle.use((handle) => handle.get(TargetState.Handle)), ApplicationCatalog.use(Struct.get('byBundle'))]);
        const named = Option.flatMap(held, ({ bundle, instance }) => Option.map(Record.get(bundles, bundle), ({ name }) => ({ name, instance })));
        return yield* Option.match(named, {
            onNone: () => Effect.succeed(Stream.never),
            onSome: ({ name, instance }) =>
                Effect.map(
                    blocking(name, (rows) => Record.get(Instance.byInstance(rows), instance)),
                    Stream.merge(prompts(server, name, instance)),
                ),
        });
    }),
    condition: Effect.fnUntraced(function* (instances: readonly Instance['instance'][], isTroubled: boolean = false) {
        const [{ session, running }, { pressure }] = yield* Effect.all([AutomationClient, Host]);
        const listed = Instance.byInstance(yield* SubscriptionRef.get(running));
        const isStrained = isTroubled || instances.some((instance) => Option.exists(Record.get(listed, instance), ({ state }) => state._tag !== 'running' || state.status._tag !== 'responding'));
        const [screen, strain] = yield* Effect.all([session, isStrained ? pressure.pipe(Effect.mapError(AutomationError.normalize), Effect.result, Effect.asSome) : Effect.succeedNone]);
        return { ...screen.pipe(Option.filter(Predicate.not(Equal.equals(AutomationRpcs.Session.make({})))), Option.bindTo('session'), Option.getOrUndefined), ...strain.pipe(Option.bindTo('pressure'), Option.getOrUndefined) };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Target };
