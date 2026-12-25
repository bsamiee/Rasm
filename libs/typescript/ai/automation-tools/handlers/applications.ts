import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server, ServerHandle } from '@rasm/mcp/server';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Context, Duration, Effect, Equivalence, HashSet, Number, Option, Predicate, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { ApplicationInterface } from '#/handle/application-interface';
import { InterfaceIndex } from '#/handle/interface-index';
import type { TargetState } from '#/handle/target-state';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [VALUES] --------------------------------------------------------------------------

const NAMES = new Intl.ListFormat('en');

// --- [TYPES] ---------------------------------------------------------------------------

type Given = Tool.Parameters<typeof Tools.applications>;
type Shown = Tool.Success<typeof Tools.applications>;

const LatestOpen = Context.Reference<{ readonly call: number }>('@rasm/automation-tools/handlers/applications/LatestOpen', { defaultValue: () => ({ call: 0 }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isWindow = Schema.is(Element.cases.container.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'prompt']));
const isPresenting = (state: Instance['state']) => Instance.windows(state).some(({ onScreen, presented, minimized, prompting, kind, title }) => onScreen && presented && !minimized && (prompting || (kind === undefined ? Boolean(title?.trim()) : isWindow(kind))));
const targetOf = ({ held }: TargetState, rows: readonly Instance[]) =>
    held.pipe(
        Option.map(Struct.get('instance')),
        Option.filter((instance) => Record.has(Instance.running(rows), instance)),
        Option.bindTo('target'),
        Option.getOrUndefined,
    );
const namesOf = (rows: readonly Installation[]) => NAMES.format(rows.map(Struct.get('name')));

// --- [OPENING]

const defaultFor = Effect.fnUntraced(function* (documents: readonly URL[]) {
    const server = yield* AutomationClient;
    const sameBundle = Equivalence.mapInput(Equivalence.String, ({ url }: Installation) => url.href);
    const listings = yield* Effect.forEach(documents, (document) => Effect.map(server.installationsOpening({ document }), Struct.get('installations')));
    const defaults = Array.dedupeWith(
        listings.flatMap((found) => Array.take(found, 1)),
        sameBundle,
    );
    const every = Array.reduce(Array.drop(listings, 1), Array.flatten(Array.take(listings, 1)), Array.intersectionWith(sameBundle));
    return yield* Predicate.isTupleOf(defaults, 1) ? Effect.succeed(defaults[0].url.href) : McpSchema.InvalidParams.make({ message: `application required, documents open by default in ${namesOf(defaults)}, every document opens in ${namesOf(every)}` });
});
const open = Effect.fnUntraced(function* ({ application, documents = [], activate = false, ...given }: Given) {
    const [server, handle, { call }] = yield* Effect.all([AutomationClient, ServerHandle, ToolCall]);
    const row = yield* Target.resolve(application ?? (yield* defaultFor(documents)));
    yield* handle.set(LatestOpen, { call });
    const stillLatest = Effect.filterOrFail(
        handle.get(LatestOpen),
        (latest) => latest.call === call,
        () => AutomationToolsError.of({ _tag: 'TargetPreempted' }, row.name),
    );
    const claim = (instance: Instance['instance']) => Effect.andThen(stillLatest, Target.set({ row, instance }));
    const starting = Struct.pick(given, ['arguments', 'environment', 'new', 'opening']);
    const isPlain = Array.isReadonlyArrayEmpty([...documents, ...Struct.keys(starting)]);
    const running = Array.findFirst(yield* SubscriptionRef.get(server.running), (each) => isPlain && each.instance === application && Instance.isAlive(each));
    const opened = yield* Option.match(running, {
        onSome: ({ instance }) => Effect.succeed({ instance, created: false, replacedOnDisk: false, failed: [], opened: Option.none<Schema.Json>() }),
        onNone: () => server.launch({ url: row.url, documents, ...starting }, ({ instance }) => Effect.andThen(Target.hold([Target.Hold.Launching({ instance, name: row.name })]), Effect.ignore(claim(instance), { log: 'Warn', message: 'target not taken at launch' }))),
    });
    yield* stillLatest;
    const activation = yield* activate ? server.activate({ instance: opened.instance }).pipe(Effect.mapError(AutomationError.normalize), Effect.result, Effect.asSome) : Effect.succeedNone;
    const live = yield* claim(opened.instance);
    const targets = yield* Server.use(({ states }) => Stream.runHead(states(Target)));
    const read = yield* new ApplicationInterface({ row, live }).read().pipe(Effect.mapError(AutomationError.normalize), Effect.result);
    const drivers = Array.countBy(Option.toArray(targets).flat(), (each) => each.targets(live.instance));
    return {
        target: live.instance,
        launched: { ...Struct.pick(opened, ['created', 'replacedOnDisk', 'failed']), ...opened.opened.pipe(Option.bindTo('reply'), Option.getOrUndefined), otherAgents: Number.max(0, drivers - 1) },
        ...activation.pipe(Option.bindTo('activation'), Option.getOrUndefined),
        ...Result.match(read, { onFailure: (failure) => ({ unread: [failure] }), onSuccess: ({ tree }) => ({ tree: { ...tree, elements: tree.elements.flatMap((element) => (element._tag === 'container' && !InterfaceIndex.Kinds.menus(element.kind) ? [{ ...element, children: [] }] : [])) } }) }),
        ...(yield* Target.condition([live.instance])),
    } satisfies Shown;
}, Effect.scoped);

// --- [CLOSING]

const close = Effect.fnUntraced(function* ({ application, wait = Duration.infinity, ...given }: Given) {
    const [server, handle] = yield* Effect.all([AutomationClient, ServerHandle]);
    const row = yield* Option.fromUndefinedOr(application).pipe(Option.map(Target.resolve), Effect.transposeOption);
    const [instances, target] = yield* Effect.all([SubscriptionRef.get(server.running), handle.get(Target)]);
    const { matched, foreign } = Option.match(row, { onNone: () => ({ matched: Record.values(Instance.running(instances)).filter(({ instance }) => HashSet.has(target.opened, instance)), foreign: [] }), onSome: target.matching(instances) });
    const closing = yield* Effect.fromOption(Option.liftPredicate(matched, Array.isReadonlyArrayNonEmpty), () =>
        Option.match(row, {
            onNone: () => McpSchema.InvalidParams.make({ message: 'application required, no opened application running' }),
            onSome: ({ name }) => AutomationError.of({ _tag: 'notOpen' }, name, { values: Array.match(foreign, { onEmpty: () => ['not running'], onNonEmpty: ([{ url }]) => [`runs from ${url.href}, not opened by you`] }) }),
        }),
    );
    yield* Target.hold(closing.map(({ instance }) => Target.Hold.Quitting({ instance })));
    const outcomes = yield* Effect.forEach(
        closing,
        ({ instance }) => server.quit({ instance, ...Struct.pick(given, ['mode']) }).pipe(Effect.timeoutOrElse({ duration: wait, orElse: () => Effect.fail(new Cause.TimeoutError(`quit unanswered in ${Duration.format(wait)}`)) }), Effect.mapError(AutomationError.normalize), Effect.result),
        { concurrency: 'unbounded' },
    );
    const exited = Array.zipWith(closing, outcomes, ({ instance }, outcome) => (Option.exists(Result.getSuccess(outcome), Predicate.not(Instance.isAlive)) ? [instance] : [])).flat();
    const listed = yield* SubscriptionRef.changes(server.running).pipe(
        Stream.filter((rows) => !exited.some((instance) => Record.has(Instance.running(rows), instance))),
        Stream.runHead,
    );
    const present = Instance.byInstance(Option.getOrElse(listed, Array.empty<Instance>));
    return { quit: Array.zipWith(closing, outcomes, (each, outcome) => ({ instance: { ...each, state: Result.match(outcome, { onSuccess: Struct.get('state'), onFailure: () => (present[each.instance] ?? each).state }) }, outcome: Result.map(outcome, Struct.pick(['released'])) })) } satisfies Shown;
}, Effect.scoped);

// --- [LISTING]

const describe = Effect.fnUntraced(function* (application: string) {
    const [server, maps, handle, row] = yield* Effect.all([AutomationClient, InterfaceMap.Store, ServerHandle, Target.find(application)]);
    const [dictionary, mapped, instances, target] = yield* Effect.all([
        Option.isNone(row.drivenBy) ? server.dictionary({ url: row.url }).pipe(Effect.mapError(AutomationError.normalize), Effect.result, Effect.asSome) : Effect.succeedNone,
        maps.read(row.identifier).pipe(Effect.mapError(AutomationError.normalize), Effect.result),
        SubscriptionRef.get(server.running),
        handle.get(Target),
    ]);
    const opening = Option.flatMap(Option.flatMap(dictionary, Result.getSuccess), Struct.get('open'));
    const scripted = Option.contains(row.scriptable, true) ? dictionary : Option.none();
    return {
        ...targetOf(target, instances),
        installation: row,
        ...opening.pipe(Option.map(Struct.get('parameters')), Option.bindTo('opening'), Option.getOrUndefined),
        maps: mapped.pipe(Result.getOrElse(Record.empty<string, InterfaceMap>), Record.map(Struct.get('coverage'))),
        instances: target.matching(instances)(row).matched,
        unread: [...row.unread, ...Array.getFailures([...Option.toArray(scripted), mapped])],
    } satisfies Shown;
});

const list = Effect.fnUntraced(function* ({ documents = [], installed = false }: Given) {
    const [catalog, server, handle] = yield* Effect.all([ApplicationCatalog, AutomationClient, ServerHandle]);
    const [bundles, instances, target, listings, registered] = yield* Effect.all([catalog.byBundle, SubscriptionRef.get(server.running), handle.get(Target), Effect.forEach(documents, (document) => server.installationsOpening({ document })), SubscriptionRef.get(server.installed)]);
    const entries = Record.values(bundles);
    const openers = Array.groupBy(
        Array.zip(listings, documents).flatMap(([{ installations }, document]) => installations.map(({ url }) => ({ bundle: url.href, document }))),
        Struct.get('bundle'),
    );
    const opening = Record.values(Record.intersection(openers, bundles, (found, row) => ({ row, opens: found.map(Struct.get('document')) })));
    const scope = Array.isReadonlyArrayEmpty(documents) ? entries.map((row) => ({ row, opens: Array.empty<URL>() })) : opening;
    const subject = `application opening ${NAMES.format(documents.map(Struct.get('href')))}`;
    yield* Array.isReadonlyArrayNonEmpty(documents) && Array.isReadonlyArrayEmpty(opening) ? SearchError.of({ subject, candidates: entries.map(Struct.get('name')) }) : Effect.void;

    const registeredBundles = new Set(registered.installations.map(({ url }) => url.href));
    const matching = target.matching(instances);
    const shown = scope
        .map(({ row, opens }) => {
            const { matched } = matching(row);
            return { row, opens, matched: row.activationPolicy === 'accessory' && !registeredBundles.has(row.url.href) ? matched.filter(({ state }) => isPresenting(state)) : matched };
        })
        .filter(({ opens, matched }) => opens.length + matched.length > 0);
    const listed = new Set(shown.map(({ row }) => row.url.href));
    const shownInstances = new Set(shown.flatMap(({ matched }) => matched.map(Struct.get('instance'))));
    const claimedBy = ApplicationCatalog.claimant(registered.installations);
    const unlisted = Record.values(Array.groupBy(Array.isReadonlyArrayEmpty(documents) ? instances.filter(({ instance, url, state }) => !shownInstances.has(instance) && !Record.has(bundles, url.href) && isPresenting(state)) : [], ({ url }) => url.href)).map((group) => {
        const [{ name, identifier, url }] = group;
        return { name: name ?? identifier, url, instances: group, drivenBy: claimedBy(identifier), opens: [] };
    });
    const outermost = entries.filter(({ url }) => {
        const folders = Array.unfold(new URL('..', url), (at) => (at.pathname === '/' ? Option.none() : Option.some([at.href, new URL('..', at)] as const)));
        return !folders.some((href) => Record.has(bundles, href));
    });
    return {
        ...targetOf(target, instances),
        applications: [...shown.map(({ row, opens, matched }) => ({ ...Struct.pick(row, ['name', 'url', 'drivenBy']), instances: matched, opens })), ...unlisted],
        ...(Array.isReadonlyArrayEmpty(documents) && { installed: installed ? outermost.filter(({ url }) => !listed.has(url.href)).map(Struct.get('name')) : outermost.length }),
    } satisfies Shown;
});

const Actions = { open, close, list: (given: Given) => (given.application === undefined ? list(given) : describe(given.application)) };
const applications = Effect.fnUntraced(function* ({ action = 'list', ...given }: Given) {
    return yield* Actions[action](given);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { applications };
