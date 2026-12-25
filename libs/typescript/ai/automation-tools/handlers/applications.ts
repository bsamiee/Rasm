import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import type { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Context, Duration, Effect, Equivalence, HashSet, Number, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { Target } from '#/target';
import { TargetState } from '#/target-state';
import type { AutomationTools } from '#/tools';

// --- [VALUES] --------------------------------------------------------------------------

const CONJUNCTION = new Intl.ListFormat('en');

// --- [TYPES] ---------------------------------------------------------------------------

type Given = Tool.Parameters<(typeof AutomationTools)['tools']['applications']>;
type Shown = Tool.Success<(typeof AutomationTools)['tools']['applications']>;

const LatestOpen = Context.Reference<{ readonly call: number }>('@rasm/automation-tools/handlers/applications/LatestOpen', { defaultValue: () => ({ call: 0 }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isWindow = Schema.is(InterfaceElement.cases.container.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'prompt']));
const isPresenting = (state: Instance['state']) => Instance.windows(state).some(({ onScreen, presented, minimized, prompting, kind, title }) => onScreen && presented && !minimized && (prompting || (kind === undefined ? Boolean(title?.trim()) : isWindow(kind))));
const targetOf = ({ target }: TargetState, instances: Instances) =>
    target.pipe(
        Option.map(Struct.get('instance')),
        Option.filter((instance) => instances.isRunning(instance)),
        Option.bindTo('target'),
        Option.getOrUndefined,
    );
const namesOf = (rows: readonly Installation[]) => CONJUNCTION.format(rows.map(Struct.get('name')));

// --- [OPENING]

const defaultFor = Effect.fnUntraced(function* (documents: readonly URL[]) {
    const client = yield* AutomationClient;
    const sameBundle = Equivalence.mapInput(Equivalence.String, ({ url }: Installation) => url.href);
    const listings = yield* Effect.forEach(documents, (document) => Effect.map(client.installationsOpening({ document }), Struct.get('installations')));
    const defaults = Array.dedupeWith(
        listings.flatMap((found) => Array.take(found, 1)),
        sameBundle,
    );
    const every = Array.reduce(Array.drop(listings, 1), Array.flatten(Array.take(listings, 1)), Array.intersectionWith(sameBundle));
    return yield* Predicate.isTupleOf(defaults, 1) ? Effect.succeed(defaults[0].url.href) : McpSchema.InvalidParams.make({ message: `application required, documents open by default in ${namesOf(defaults)}, every document opens in ${namesOf(every)}` });
});
const open = Effect.fnUntraced(function* ({ application, documents = [], activate = false, ...given }: Given) {
    const [client, handle, target, { call }] = yield* Effect.all([AutomationClient, Handle, Target, ToolCall]);
    const row = yield* target.findUnclaimed(application ?? (yield* defaultFor(documents)));
    yield* handle.set(LatestOpen, { call });
    const stillLatest = Effect.filterOrFail(
        handle.get(LatestOpen),
        (latest) => latest.call === call,
        () => AutomationToolsError.of({ _tag: 'TargetPreempted' }, row.name),
    );
    const claim = (instance: Instance['instance']) => Effect.andThen(stillLatest, target.set(row, instance));
    const starting = Struct.pick(given, ['arguments', 'environment', 'new', 'opening']);
    const isPlain = Array.isReadonlyArrayEmpty(documents) && Struct.keys(starting).every((field) => starting[field] === false);
    const running = Array.findFirst((yield* client.instances.get).running, ({ instance }) => isPlain && instance === application);
    const opened = yield* Option.match(running, {
        onSome: ({ instance }) => Effect.succeed({ instance, created: false, replacedOnDisk: false, failed: [], opened: Option.none<Schema.Json>() }),
        onNone: () => client.launch({ url: row.url, documents, ...starting }, ({ instance }) => Effect.andThen(target.lease([Target.InstanceLease.cases.launching.make({ instance, name: row.name })]), Effect.ignore(claim(instance), { log: 'Warn', message: 'target not taken at launch' }))),
    });
    yield* stillLatest;
    const activation = yield* activate ? client.activate({ instance: opened.instance }).pipe(AutomationError.toResult, Effect.asSome) : Effect.succeedNone;
    const held = yield* claim(opened.instance);
    const { live } = held;
    const states = yield* Server.use((server) => Stream.runHead(server.states(TargetState.Current)));
    const read = yield* held.read().pipe(AutomationError.toResult);
    const drivers = Array.countBy(Option.toArray(states).flat(), (each) => each.isTarget(live.instance));
    return {
        target: live.instance,
        launched: { ...Struct.pick(opened, ['created', 'replacedOnDisk', 'failed']), ...opened.opened.pipe(Option.bindTo('reply'), Option.getOrUndefined), otherAgents: Number.max(0, drivers - 1) },
        ...activation.pipe(Option.bindTo('activation'), Option.getOrUndefined),
        ...Result.match(read, { onFailure: (failure) => ({ unread: [failure] }), onSuccess: ({ tree }) => ({ tree: { ...tree, elements: tree.elements.flatMap((element) => (element._tag === 'container' && !InterfaceOutline.Kinds.menus(element.kind) ? [{ ...element, children: [] }] : [])) } }) }),
        ...(yield* target.condition([live.instance])),
    } satisfies Shown;
}, Effect.scoped);

// --- [CLOSING]

const close = Effect.fnUntraced(function* ({ application: named, wait = Duration.infinity, ...given }: Given) {
    const [client, handle, target] = yield* Effect.all([AutomationClient, Handle, Target]);
    const row = yield* Option.fromUndefinedOr(named).pipe(Option.map(target.findUnclaimed), Effect.transposeOption);
    const [instances, state] = yield* Effect.all([client.instances.get, handle.get(TargetState.Current)]);
    const { matched, foreign } = Option.match(row, { onNone: () => ({ matched: instances.running.filter(({ instance }) => HashSet.has(state.opened, instance)), foreign: [] }), onSome: (application) => state.matching(instances, application) });
    const closing = yield* Effect.fromOption(Option.liftPredicate(matched, Array.isReadonlyArrayNonEmpty), () =>
        Option.match(row, {
            onNone: () => McpSchema.InvalidParams.make({ message: 'application required, no opened application running' }),
            onSome: ({ name }) => AutomationError.of({ _tag: 'notOpen' }, name, { values: Array.match(foreign, { onEmpty: () => ['not running'], onNonEmpty: ([{ url }]) => [`runs from ${url.href}, not opened by you`] }) }),
        }),
    );
    yield* target.lease(closing.map(({ instance }) => Target.InstanceLease.cases.quitting.make({ instance })));
    const outcomes = yield* Effect.forEach(closing, ({ instance }) => client.quit({ instance, ...Struct.pick(given, ['mode']) }).pipe(Effect.timeoutOrElse({ duration: wait, orElse: () => Effect.fail(new Cause.TimeoutError(`quit unanswered in ${Duration.format(wait)}`)) }), AutomationError.toResult), {
        concurrency: 'unbounded',
    });
    const exited = Array.zipWith(closing, outcomes, ({ instance }, outcome) => (Option.exists(Result.getSuccess(outcome), Predicate.not(Instance.isAlive)) ? [instance] : [])).flat();
    const present = yield* client.instances.changes.pipe(
        Stream.filter((now) => !exited.some((instance) => now.isRunning(instance))),
        Stream.runHead,
        Effect.map(Option.getOrElse(() => instances)),
    );
    return {
        quit: Array.zipWith(closing, outcomes, (each, outcome) => ({ instance: { ...each, state: Result.match(outcome, { onSuccess: Struct.get('state'), onFailure: () => Option.getOrElse(present.get(each.instance), () => each).state }) }, outcome: Result.map(outcome, Struct.pick(['released'])) })),
    } satisfies Shown;
}, Effect.scoped);

// --- [LISTING]

const describe = Effect.fnUntraced(function* (application: string) {
    const [client, maps, handle, row] = yield* Effect.all([AutomationClient, InterfaceMaps, Handle, Target.use(({ find }) => find(application))]);
    const [dictionary, mapped, instances, target] = yield* Effect.all([Option.isNone(row.drivenBy) ? client.dictionary({ url: row.url }).pipe(AutomationError.toResult, Effect.asSome) : Effect.succeedNone, maps.read(row.identifier).pipe(AutomationError.toResult), client.instances.get, handle.get(TargetState.Current)]);
    const opening = Option.flatMap(Option.flatMap(dictionary, Result.getSuccess), Struct.get('open'));
    const scripted = Option.contains(row.scriptable, true) ? dictionary : Option.none();
    return {
        ...targetOf(target, instances),
        installation: row,
        ...opening.pipe(Option.map(Struct.get('parameters')), Option.bindTo('opening'), Option.getOrUndefined),
        maps: mapped.pipe(Result.getOrElse(Record.empty<string, InterfaceMap>), Record.map(Struct.get('coverage'))),
        instances: target.matching(instances, row).matched,
        unread: [...row.unread, ...Array.getFailures([...Option.toArray(scripted), mapped])],
    } satisfies Shown;
});

const list = Effect.fnUntraced(function* ({ documents = [], installed = false }: Given) {
    const [catalog, client, handle] = yield* Effect.all([ApplicationCatalog, AutomationClient, Handle]);
    const [bundles, instances, target, listings, registered] = yield* Effect.all([catalog.byBundle, client.instances.get, handle.get(TargetState.Current), Effect.forEach(documents, (document) => client.installationsOpening({ document })), client.installed.get]);
    const entries = Record.values(bundles);
    const openers = Array.groupBy(
        Array.zip(listings, documents).flatMap(([{ installations }, document]) => installations.map(({ url }) => ({ bundle: url.href, document }))),
        Struct.get('bundle'),
    );
    const opening = Record.values(Record.intersection(openers, bundles, (found, row) => ({ row, opens: found.map(Struct.get('document')) })));
    const scope = Array.isReadonlyArrayEmpty(documents) ? entries.map((row) => ({ row, opens: Array.empty<URL>() })) : opening;
    const subject = `application opening ${CONJUNCTION.format(documents.map(Struct.get('href')))}`;
    yield* Array.isReadonlyArrayNonEmpty(documents) && Array.isReadonlyArrayEmpty(opening) ? SearchError.from({ _tag: 'Missing' }, subject, { candidates: entries.map(Struct.get('name')) })() : Effect.void;

    const registeredBundles = new Set(registered.installations.map(({ url }) => url.href));
    const shown = scope
        .map(({ row, opens }) => {
            const { matched } = target.matching(instances, row);
            return { row, opens, matched: row.activationPolicy === 'accessory' && !registeredBundles.has(row.url.href) ? matched.filter(({ state }) => isPresenting(state)) : matched };
        })
        .filter(({ opens, matched }) => opens.length + matched.length > 0);
    const listed = new Set(shown.map(({ row }) => row.url.href));
    const shownInstances = new Set(shown.flatMap(({ matched }) => matched.map(Struct.get('instance'))));
    const strays = Array.isReadonlyArrayEmpty(documents) ? instances.rows.filter(({ instance, url, state }) => !shownInstances.has(instance) && !Record.has(bundles, url.href) && isPresenting(state)) : [];
    const unlisted = yield* Effect.forEach(Record.values(Array.groupBy(strays, ({ url }) => url.href)), (group) => {
        const [{ name, identifier, url }] = group;
        return Effect.map(catalog.owner(identifier), (drivenBy) => ({ name: name ?? identifier, url, instances: group, drivenBy, opens: [] }));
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
