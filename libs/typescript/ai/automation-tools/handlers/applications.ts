import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Equivalence, HashSet, Number, Option, Predicate, Record, Ref, Result, Schema, Stream, Struct } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import type { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { Target } from '#/target';
import { TargetState } from '#/target-state';
import type { AutomationTools } from '#/tools';

// --- [VALUES] --------------------------------------------------------------------------

const CONJUNCTION = new Intl.ListFormat('en');

// --- [TYPES] ---------------------------------------------------------------------------

type ApplicationsParameters = Tool.Parameters<(typeof AutomationTools)['tools']['applications']>;
type ApplicationsResult = Tool.Success<(typeof AutomationTools)['tools']['applications']>;

const decodeInstance = Schema.decodeOption(Instance.fields.instance);
const noInstances = new Instances({ entries: [] });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPresenting = (state: Instance['state']) => Instance.windows(state).some(({ onScreen, presented, minimized, prompting, kind, title }) => onScreen && presented && !minimized && (prompting || (kind === undefined ? Boolean(title?.trim()) : InterfaceOutline.Kinds.isWindow(kind))));
const targetOf = ({ selected }: TargetState, instances: Instances) =>
    selected.pipe(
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
    const openers = yield* Effect.forEach(documents, (document) => client.installationsOpening({ document }));
    const listings = openers.map(Struct.get('installations'));
    const defaults = Array.dedupe(openers.flatMap(({ default: url }) => Array.fromNullishOr(url?.href)));
    const every = Array.reduce(Array.drop(listings, 1), Array.flatten(Array.take(listings, 1)), Array.intersectionWith(sameBundle));
    const available = Array.findFirst(every, ({ url }) => openers.every((listing) => listing.default?.href === url.href));
    const listed = Record.fromIterableBy(listings.flat(), ({ url }) => url.href);
    const defaultNames = defaults.map((href) => Record.get(listed, href).pipe(Option.match({ onSome: Struct.get('name'), onNone: () => href })));
    return yield* Effect.fromOption(Option.map(available, ({ url }) => url.href), () => McpSchema.InvalidParams.make({ message: `application required, ${Array.isReadonlyArrayEmpty(defaults) ? 'no default application was reported' : `documents open by default in ${CONJUNCTION.format(defaultNames)}`}, ${Array.isReadonlyArrayEmpty(every) ? 'no application opens every document' : `every document opens in ${namesOf(every)}`}` }));
});
const open = Effect.fnUntraced(function* ({ application, documents = [], activate = false, ...options }: ApplicationsParameters) {
    const [client, handle, target] = yield* Effect.all([AutomationClient, Handle, Target]);
    const revision = yield* target.beginOpen;
    const row = yield* target.findUnclaimed(application ?? (yield* defaultFor(documents)));
    const stillLatest = Effect.filterOrFail(
        handle.get(TargetState.Current),
        ({ opening }) => opening.revision === revision,
        () => AutomationToolsError.of({ _tag: 'TargetPreempted' }, row.name),
    );
    const setTarget = (instance: Instance['instance']) => target.set(row, instance, revision);
    const starting = Struct.pick(options, ['arguments', 'environment', 'new', 'openParameters', 'within']);
    const selected = Option.flatMap(Option.fromUndefinedOr(application), decodeInstance);
    const isPlain = Array.isReadonlyArrayEmpty(documents) && !starting.new && Array.isReadonlyArrayEmpty(starting.arguments ?? []) && Struct.keys(starting.environment ?? {}).length + Struct.keys(starting.openParameters ?? {}).length === 0;
    const running = yield* Option.filter(selected, () => isPlain).pipe(Option.map((instance) => Effect.map(client.instances.get, (instances) => Option.liftPredicate(instance, (each) => instances.isRunning(each)))), Effect.transposeOption, Effect.map(Option.flatten));
    const destination = isPlain || starting.new === true ? undefined : selected.pipe(Option.bindTo('instance'), Option.getOrUndefined);
    yield* stillLatest;
    const early = yield* Ref.make(Option.none<ApplicationInterface>());
    const opened = yield* Option.match(running, {
        onSome: (instance) => Effect.succeed({ instance, created: false, replacedOnDisk: false, failed: [], opened: Option.none<Schema.Json>(), activation: Option.none<never>() }),
        onNone: () => client.launch({ url: row.url, documents, ...starting, ...destination, ...(activate && { activate }) }, ({ instance }) =>
            target.lease([{ _tag: 'launching', instance, name: row.name }]).pipe(Effect.andThen(setTarget(instance)), Effect.tap((selected) => Ref.set(early, Option.some(selected))), Effect.ignore({ log: 'Warn', message: 'target selection at launch failed' })),
        ),
    });
    yield* stillLatest;
    const activation = yield* activate && Option.isSome(running) ? client.activate({ instance: opened.instance }).pipe(AutomationError.toResult, Effect.asSome) : Effect.succeed(opened.activation);
    const applicationInterface = yield* Effect.flatMap(Ref.get(early), Option.match({ onNone: () => setTarget(opened.instance), onSome: Effect.succeed }));
    const { watched } = applicationInterface;
    const states = yield* Server.use((server) => Stream.runHead(server.states(TargetState.Current)));
    const read = yield* applicationInterface.read().pipe(AutomationError.toResult);
    const drivers = Array.countBy(Option.toArray(states).flat(), (each) => each.isTarget(watched.instance));
    return {
        target: watched.instance,
        launched: { ...Struct.pick(opened, ['created', 'replacedOnDisk', 'failed']), ...opened.opened.pipe(Option.bindTo('reply'), Option.getOrUndefined), otherAgents: Number.max(0, drivers - 1) },
        ...activation.pipe(Option.bindTo('activation'), Option.getOrUndefined),
        ...Result.match(read, { onFailure: (failure) => ({ unreadable: [failure] }), onSuccess: ({ tree }) => ({ tree: { ...tree, elements: InterfaceOutline.contentContainers(tree).map((element) => ({ ...element, children: [] })) } }) }),
        ...(yield* target.hostState([watched.instance])),
    } satisfies ApplicationsResult;
}, Effect.scoped);

// --- [CLOSING]

const close = Effect.fnUntraced(function* ({ application, ...options }: ApplicationsParameters) {
    const [client, handle, target] = yield* Effect.all([AutomationClient, Handle, Target]);
    const row = yield* Option.fromUndefinedOr(application).pipe(Option.map(target.findUnclaimed), Effect.transposeOption);
    const [instances, state] = yield* Effect.all([client.instances.get, handle.get(TargetState.Current)]);
    const { matched, foreign } = Option.match(row, { onNone: () => ({ matched: instances.running.filter(({ instance }) => HashSet.has(state.opened, instance)), foreign: [] }), onSome: (each) => state.matching(instances, each) });
    const selected = Option.flatMap(Option.fromUndefinedOr(application), decodeInstance);
    const leaving = yield* Effect.fromOption(Option.liftPredicate(matched.filter(({ instance }) => Option.match(selected, { onNone: () => true, onSome: (exact) => exact === instance })), Array.isReadonlyArrayNonEmpty), () =>
        Option.match(row, {
            onNone: () => McpSchema.InvalidParams.make({ message: 'application required, no opened application running' }),
            onSome: ({ name }) => AutomationError.of({ _tag: 'notOpen' }, name, { values: Array.match(foreign, { onEmpty: () => ['not running'], onNonEmpty: ([{ url }]) => [`runs from ${url.href}, not opened by you`] }) }),
        }),
    );
    yield* target.lease(leaving.map(({ instance }) => ({ _tag: 'quitting', instance })));
    const outcomes = yield* Effect.forEach(leaving, ({ instance }) => client.quit({ instance, ...Struct.renameKeys(Struct.pick(options, ['quitMode', 'wait']), { quitMode: 'mode', wait: 'within' }) }).pipe(AutomationError.toResult), { concurrency: 'unbounded' });
    const exited = Array.zipWith(leaving, outcomes, ({ instance }, outcome) => (Option.exists(Result.getSuccess(outcome), Predicate.not(Instance.isRunning)) ? [instance] : [])).flat();
    const present = yield* client.instances.changes.pipe(
        Stream.filter((now) => !exited.some((instance) => now.isRunning(instance))),
        Stream.runHead,
        Effect.map(Option.getOrElse(() => instances)),
    );
    return {
        quit: Array.zipWith(leaving, outcomes, (each, outcome) => ({ instance: { ...each, state: Result.match(outcome, { onSuccess: Struct.get('state'), onFailure: () => Option.getOrElse(present.get(each.instance), () => each).state }) }, outcome: Result.map(outcome, Struct.pick(['released'])) })),
    } satisfies ApplicationsResult;
}, Effect.scoped);

// --- [LISTING]

const describe = Effect.fnUntraced(function* (application: string) {
    const [client, maps, handle, row] = yield* Effect.all([AutomationClient, InterfaceMaps, Handle, Target.use(({ find }) => find(application))]);
    const instance = decodeInstance(application).pipe(Option.bindTo('instance'), Option.getOrUndefined);
    const [dictionary, mapped, listed, target] = yield* Effect.all([Option.isNone(row.drivenBy) ? client.dictionary({ url: row.url, ...instance }).pipe(AutomationError.toResult, Effect.asSome) : Effect.succeedNone, maps.read(row.identifier).pipe(AutomationError.toResult), Effect.result(client.instances.get), handle.get(TargetState.Current)]);
    const instances = Result.getOrElse(listed, () => noInstances);
    const openCommand = Option.flatMap(Option.flatMap(dictionary, Result.getSuccess), Struct.get('open'));
    const scripted = Option.contains(row.scriptable, true) ? dictionary : Option.none();
    return {
        ...targetOf(target, instances),
        installation: row,
        ...openCommand.pipe(Option.map(Struct.get('parameters')), Option.bindTo('openParameters'), Option.getOrUndefined),
        maps: mapped.pipe(Result.getOrElse(Record.empty<string, InterfaceMap>), Record.map(Struct.get('coverage'))),
        instances: target.matching(instances, row).matched,
        unreadable: [...row.unreadable, ...Array.getFailures([...Option.toArray(scripted), mapped, listed])],
    } satisfies ApplicationsResult;
});

const list = Effect.fnUntraced(function* ({ documents = [], installed = false }: ApplicationsParameters) {
    const [catalog, client, handle] = yield* Effect.all([ApplicationCatalog, AutomationClient, Handle]);
    const [bundles, listedInstances, target, listings, registered] = yield* Effect.all([catalog.byBundle, Effect.result(client.instances.get), handle.get(TargetState.Current), Effect.forEach(documents, (document) => client.installationsOpening({ document })), client.installed.get]);
    const instances = Result.getOrElse(listedInstances, () => noInstances);
    const discovered = Record.values(Record.fromIterableBy(listings.flatMap(({ installations }) => installations.filter(({ url }) => !Record.has(bundles, url.href))), ({ url }) => url.href));
    const additional = yield* Array.match(discovered, { onEmpty: () => Effect.succeed([]), onNonEmpty: catalog.identifyInstallations });
    const offered = { ...bundles, ...Record.fromIterableBy(additional, ({ url }) => url.href) };
    const entries = Record.values(offered);
    const openers = Array.groupBy(
        Array.zip(listings, documents).flatMap(([{ installations }, document]) => installations.map(({ url }) => ({ bundle: url.href, document }))),
        Struct.get('bundle'),
    );
    const opening = Record.values(Record.intersection(openers, offered, (matches, row) => ({ row, opens: matches.map(Struct.get('document')) })));
    const scope = Array.isReadonlyArrayEmpty(documents) ? entries.map((row) => ({ row, opens: Array.empty<URL>() })) : opening;
    const subject = `application opening ${CONJUNCTION.format(documents.map(Struct.get('href')))}`;
    yield* Array.isReadonlyArrayNonEmpty(documents) && Array.isReadonlyArrayEmpty(opening) ? SearchError.from({ _tag: 'Missing' }, subject, { candidates: entries.map(Struct.get('name')) })() : Effect.void;

    const registeredBundles = new Set(registered.installations.map(({ url }) => url.href));
    const rows = scope
        .map(({ row, opens }) => {
            const { matched } = target.matching(instances, row);
            return { row, opens, matched: row.activationPolicy === 'accessory' && !registeredBundles.has(row.url.href) ? matched.filter(({ state }) => isPresenting(state)) : matched };
        })
        .filter(({ opens, matched }) => opens.length + matched.length > 0);
    const listed = new Set(rows.map(({ row }) => row.url.href));
    const shownInstances = new Set(rows.flatMap(({ matched }) => matched.map(Struct.get('instance'))));
    const unlistedInstances = Array.isReadonlyArrayEmpty(documents) ? instances.entries.filter(({ instance, url, state }) => !shownInstances.has(instance) && !Record.has(bundles, url.href) && isPresenting(state)) : [];
    const unlisted = yield* Effect.forEach(Record.values(Array.groupBy(unlistedInstances, ({ url }) => url.href)), (group) => {
        const [{ name, identifier, url }] = group;
        return Effect.map(catalog.drivenBy(identifier), (drivenBy) => ({ name: name ?? identifier, url, instances: group, drivenBy, opens: [] }));
    });
    const outermost = entries.filter(({ url }) => {
        const folders = Array.unfold(new URL('..', url), (folder) => (folder.pathname === '/' ? Option.none() : Option.some([folder.href, new URL('..', folder)] as const)));
        return !folders.some((href) => Record.has(bundles, href));
    });
    return {
        ...targetOf(target, instances),
        applications: [...rows.map(({ row, opens, matched }) => ({ ...Struct.pick(row, ['name', 'url', 'drivenBy']), instances: matched, opens })), ...unlisted],
        unreadable: [...Array.getFailures([listedInstances]), ...listings.flatMap(({ unreadable }) => unreadable)],
        ...(Array.isReadonlyArrayEmpty(documents) && { installed: installed ? outermost.filter(({ url }) => !listed.has(url.href)).map(Struct.get('name')) : outermost.length }),
    } satisfies ApplicationsResult;
});

const operations = { open, close, list: (options: ApplicationsParameters) => (options.application === undefined ? list(options) : describe(options.application)) };
const applications = Effect.fnUntraced(function* ({ action = 'list', ...options }: ApplicationsParameters) {
    return yield* operations[action](options);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { applications };
