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
import { Array, Effect, Equivalence, HashSet, Number, Option, Record, Ref, Result, type Schema, Stream, Struct } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { references } from '#/references';
import { Target } from '#/target';
import { TargetState } from '#/target-state';
import type { AutomationTools } from '#/tools';

// --- [VALUES] --------------------------------------------------------------------------

const CONJUNCTION = new Intl.ListFormat('en');

// --- [TYPES] ---------------------------------------------------------------------------

type ApplicationsParameters = Tool.Parameters<(typeof AutomationTools)['tools']['applications']>;
type ApplicationsResult = Tool.Success<(typeof AutomationTools)['tools']['applications']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const openersFor = Effect.fnUntraced(function* (documents: readonly URL[]) {
    const client = yield* AutomationClient;
    const unique = Array.dedupeWith(documents, Equivalence.mapInput(Equivalence.String, Struct.get('href')));
    return yield* Effect.forEach(unique, (document) => Effect.map(client.installationsOpening({ document }), Struct.assign({ document })), { concurrency: 'unbounded' });
});

// --- [OPENING]

const defaultFor = Effect.fnUntraced(function* (documents: readonly URL[]) {
    const openers = yield* openersFor(documents);
    const common = Option.flatMapNullishOr(Array.head(openers), (first) => first.default?.href).pipe(Option.filter((href) => openers.every((listing) => listing.default?.href === href && listing.installations.some(({ url }) => url.href === href))));
    return yield* Effect.fromOption(common, () => {
        const listings = openers.map(Struct.get('installations'));
        const sameBundle = Equivalence.mapInput(Equivalence.String, ({ url }: Installation) => url.href);
        const [first = [], ...rest] = listings;
        const every = Array.reduce(rest, first, Array.intersectionWith(sameBundle));
        const listed = Record.fromIterableBy(listings.flat(), ({ url }) => url.href);
        const defaults = Array.dedupe(Array.flatMapNullishOr(openers, (listing) => listing.default?.href));
        const names = defaults.map((href) => listed[href]?.name ?? href);
        const missing = openers.filter((listing) => listing.default === undefined).map(({ document }) => document.href);
        const reason = Array.isReadonlyArrayNonEmpty(missing) ? `no default application was reported for ${CONJUNCTION.format(missing)}` : `documents open by default in ${CONJUNCTION.format(names)}`;
        return McpSchema.InvalidParams.make({ message: `application required, ${reason}, ${Array.isReadonlyArrayEmpty(every) ? 'no application opens every document' : `every document opens in ${CONJUNCTION.format(every.map(Struct.get('name')))}`}` });
    });
});

const open = Effect.fnUntraced(function* ({ application, documents = [], activate = false, ...options }: ApplicationsParameters) {
    const [client, handle, target] = yield* Effect.all([AutomationClient, Handle, Target]);
    const { connection } = client;
    const revision = yield* target.beginOpen;
    const row = yield* target.findUnclaimed(application ?? (yield* defaultFor(documents)));
    const stillLatest = Effect.filterOrFail(
        handle.get(TargetState.Current),
        ({ opening }) => opening.revision === revision,
        () => AutomationToolsError.of({ _tag: 'TargetPreempted' }, row.name),
    );
    const setTarget = (instance: Instance['instance']) => target.set(row, instance, revision, connection);
    const starting = Struct.pick(options, ['arguments', 'environment', 'new', 'presentation', 'openParameters', 'within']);
    const selected = starting.new === true ? Option.none<Instance['instance']>() : TargetState.decodeInstance(application);
    yield* Option.match(selected, {
        onNone: () => Effect.void,
        onSome: (instance) =>
            Effect.filterOrFail(
                client.instances.get,
                (listed) => listed.isRunning(instance),
                () => AutomationError.of({ _tag: 'notOpen' }, instance),
            ),
    });
    const isPlain = starting.presentation === undefined && Array.isReadonlyArrayEmpty(documents) && Array.isReadonlyArrayEmpty(starting.arguments ?? []) && Struct.keys(starting.environment ?? {}).length + Struct.keys(starting.openParameters ?? {}).length === 0;
    const running = isPlain ? selected : Option.none<Instance['instance']>();
    const destination = selected.pipe(Option.bindTo('instance'), Option.getOrUndefined);
    yield* stillLatest;
    const early = yield* Ref.make(Option.none<Result.Result<ApplicationInterface, Error>>());
    const opened = yield* Option.match(running, {
        onSome: (instance) => Effect.succeed({ instance, created: false, replacedOnDisk: false, failed: [], opened: Option.none<Schema.Json>(), activation: Option.none<never>() }),
        onNone: () =>
            client.launch({ url: row.url, documents, ...starting, ...destination, ...(activate && { activate }) }, ({ instance }) =>
                target.lease([{ _tag: 'launching', instance, name: row.name }]).pipe(
                    Effect.andThen(setTarget(instance)),
                    Effect.result,
                    Effect.flatMap((selection) => Ref.set(early, Option.some(selection))),
                ),
            ),
    });
    yield* stillLatest;
    const activation = yield* activate && Option.isSome(running) ? client.activate({ instance: opened.instance }).pipe(AutomationError.toResult, Effect.asSome) : Effect.succeed(opened.activation);
    const applicationInterface = yield* Effect.flatMap(Ref.get(early), Option.match({ onNone: () => setTarget(opened.instance), onSome: Effect.fromResult }));
    const { watched } = applicationInterface;
    const initial = applicationInterface.read();
    const outline = initial.pipe(
        Effect.catchIf(AutomationError.hasReason('unanswered'), () => Effect.andThen(stillLatest, initial)),
        AutomationError.toResult,
    );
    const [states, read] = yield* Effect.all([Server.use((server) => Stream.runHead(server.states(TargetState.Current))), outline], { concurrency: 'unbounded' });
    const drivers = Array.countBy(Option.toArray(states).flat(), (each) => each.isTarget(watched.instance));
    const host = yield* target.hostState([watched.instance]);
    const elements = Result.match(read, { onFailure: () => [], onSuccess: ({ tree }) => InterfaceOutline.contentContainers(tree).map((element) => ({ ...element, children: [] })) });
    yield* ApplicationInterface.issue(watched.instance, elements.flatMap(references.element), { target: applicationInterface });
    yield* stillLatest;
    yield* applicationInterface.ensureAttached;
    return {
        target: watched.instance,
        launched: { ...Struct.pick(opened, ['created', 'replacedOnDisk', 'failed']), ...opened.opened.pipe(Option.bindTo('reply'), Option.getOrUndefined), otherAgents: Number.max(0, drivers - 1) },
        ...activation.pipe(Option.bindTo('activation'), Option.getOrUndefined),
        ...Result.match(read, { onFailure: (failure) => ({ unreadable: [failure] }), onSuccess: ({ tree }) => ({ tree: { ...tree, elements } }) }),
        ...host,
    } satisfies ApplicationsResult;
}, Effect.scoped);

// --- [CLOSING]

const close = Effect.fnUntraced(function* ({ application, ...options }: ApplicationsParameters) {
    const [client, handle, target] = yield* Effect.all([AutomationClient, Handle, Target]);
    const row = yield* Option.fromUndefinedOr(application).pipe(Option.map(target.findUnclaimed), Effect.transposeOption);
    const [instances, state] = yield* Effect.all([client.instances.get, handle.get(TargetState.Current)]);
    const { matched, foreign } = Option.match(row, { onNone: () => ({ matched: instances.running.filter(({ instance }) => HashSet.has(state.opened, instance)), foreign: [] }), onSome: (each) => state.matching(instances, each) });
    const selected = TargetState.decodeInstance(application);
    const leaving = yield* Effect.fromOption(
        Option.liftPredicate(
            matched.filter(({ instance }) => Option.match(selected, { onNone: () => true, onSome: (exact) => exact === instance })),
            Array.isReadonlyArrayNonEmpty,
        ),
        () =>
            Option.match(row, {
                onNone: () => McpSchema.InvalidParams.make({ message: 'application required, no opened application running' }),
                onSome: ({ name }) => AutomationError.of({ _tag: 'notOpen' }, name, { values: Array.match(foreign, { onEmpty: () => ['not running'], onNonEmpty: ([{ url }]) => [`runs from ${url.href}, not opened by you`] }) }),
            }),
    );
    yield* target.lease(leaving.map(({ instance, name, identifier }) => ({ _tag: 'quitting', instance, name: name ?? identifier })));
    const request = Struct.renameKeys(Struct.pick(options, ['quitMode', 'wait']), { quitMode: 'mode', wait: 'within' });
    const outcomes = yield* Effect.forEach(
        leaving,
        (each) =>
            client.quit({ instance: each.instance, ...request }).pipe(
                AutomationError.toResult,
                Effect.map((outcome) => ({ each, outcome })),
            ),
        { concurrency: 'unbounded' },
    );
    const exited = outcomes.flatMap(({ each, outcome }) => (Result.isSuccess(outcome) && !Instance.isRunning(outcome.success) ? [each.instance] : []));
    const present = yield* Array.isReadonlyArrayEmpty(exited) && outcomes.every(({ outcome }) => Result.isSuccess(outcome))
        ? Effect.succeed(instances)
        : client.instances.changes.pipe(
              Stream.filter((now) => !exited.some((instance) => now.isRunning(instance))),
              Stream.runHead,
              Effect.map(Option.getOrElse(() => instances)),
          );
    return { quit: outcomes.map(({ each, outcome }) => ({ instance: { ...each, state: Result.match(outcome, { onSuccess: Struct.get('state'), onFailure: () => Option.getOrElse(present.get(each.instance), () => each).state }) }, outcome: Result.map(outcome, Struct.pick(['released'])) })) } satisfies ApplicationsResult;
}, Effect.scoped);

// --- [LISTING]

const targetOf = ({ selected }: TargetState, instances: Instances) =>
    selected.pipe(
        Option.map(Struct.get('instance')),
        Option.filter((instance) => instances.isRunning(instance)),
        Option.bindTo('target'),
        Option.getOrUndefined,
    );

const isPresenting = (state: Instance['state']) => Instance.windows(state).some(({ onScreen, presented, minimized, prompting, kind, title }) => onScreen && presented && !minimized && (prompting || (kind === undefined ? Boolean(title?.trim()) : InterfaceOutline.Kinds.isWindow(kind))));

const describe = Effect.fnUntraced(function* (application: string) {
    const [client, maps, handle, { row, listed }] = yield* Effect.all([AutomationClient, InterfaceMaps, Handle, Target.use(({ find }) => find(application))]);
    const instance = TargetState.decodeInstance(application).pipe(Option.bindTo('instance'), Option.getOrUndefined);
    const selected = Effect.filterOrFail(
        client.installation({ url: row.url }),
        (fresh) => fresh.url.href === row.url.href && fresh.identifier === row.identifier,
        () => AutomationError.of({ _tag: 'absent' }, row.name),
    );
    const [detail, terms, mapped, target] = yield* Effect.all(
        [
            Option.isSome(row.appIntents) ? Effect.succeed(Result.succeed(row)) : AutomationError.toResult(selected),
            Option.isNone(row.drivenBy) ? client.dictionary({ url: row.url, ...instance }).pipe(AutomationError.toResult, Effect.asSome) : Effect.succeedNone,
            maps.read(row.identifier).pipe(AutomationError.toResult),
            handle.get(TargetState.Current),
        ],
        { concurrency: 'unbounded' },
    );
    const installation = Result.getOrElse(detail, () => row);
    const instances = Result.getOrElse(listed, () => Instances.empty);
    const dictionary = Result.isFailure(detail) && AutomationError.hasReason('absent')(detail.failure) ? Option.none() : terms;
    const openCommand = Option.flatMap(Option.flatMap(dictionary, Result.getSuccess), Struct.get('open'));
    const scripted = Option.contains(installation.scriptable, true) ? dictionary : Option.none();
    return {
        ...targetOf(target, instances),
        installation: { ...row, ...Struct.pick(installation, ['scriptable', 'quarantine', 'appIntents']) },
        ...openCommand.pipe(Option.map(Struct.get('parameters')), Option.bindTo('openParameters'), Option.getOrUndefined),
        maps: mapped.pipe(Result.getOrElse(Record.empty<string, InterfaceMap>), Record.map(Struct.get('coverage'))),
        instances: target.matching(instances, row).matched,
        unreadable: Array.dedupe([...row.unreadable, ...installation.unreadable, ...Array.getFailures([detail, ...Option.toArray(scripted), mapped, listed])]),
    } satisfies ApplicationsResult;
});

const list = Effect.fnUntraced(function* ({ documents = [], installed = false }: ApplicationsParameters) {
    const [catalog, client, handle] = yield* Effect.all([ApplicationCatalog, AutomationClient, Handle]);
    const [bundles, listedInstances, target, listings, registered] = yield* Effect.all([catalog.byBundle, Effect.result(client.instances.get), handle.get(TargetState.Current), openersFor(documents), client.installed.get], { concurrency: 'unbounded' });
    const instances = Result.getOrElse(listedInstances, () => Instances.empty);
    const openers = Array.groupBy(
        listings.flatMap(({ installations, document }) => installations.map((installation) => ({ installation, document }))),
        ({ installation }) => installation.url.href,
    );
    const discovered = Record.toEntries(openers).flatMap(([href, matches]) => (Record.has(bundles, href) ? [] : [Array.lastNonEmpty(matches).installation]));
    const additional = yield* Array.match(discovered, { onEmpty: () => Effect.succeed([]), onNonEmpty: catalog.identifyInstallations });
    const offered = { ...bundles, ...Record.fromIterableBy(additional, ({ url }) => url.href) };
    const entries = Record.values(offered);
    const opening = Record.values(Record.intersection(openers, offered, (matches, row) => ({ row, opens: matches.map(Struct.get('document')) })));
    const all = Array.isReadonlyArrayEmpty(documents);
    const scope = all ? entries.map((row) => ({ row, opens: Array.empty<URL>() })) : opening;
    const subject = `application opening ${CONJUNCTION.format(documents.map(Struct.get('href')))}`;
    yield* !all && Array.isReadonlyArrayEmpty(opening) ? SearchError.from({ _tag: 'Missing' }, subject, { candidates: entries.map(Struct.get('name')) })() : Effect.void;
    const registeredBundles = new Set(registered.installations.map(({ url }) => url.href));
    const rows = scope
        .map(({ row, opens }) => {
            const { matched } = target.matching(instances, row);
            return { row, opens, matched: row.activationPolicy === 'accessory' && !registeredBundles.has(row.url.href) ? matched.filter(({ state }) => isPresenting(state)) : matched };
        })
        .filter(({ opens, matched }) => opens.length + matched.length > 0);
    const listed = new Set(rows.map(({ row }) => row.url.href));
    const shownInstances = new Set(rows.flatMap(({ matched }) => matched.map(Struct.get('instance'))));
    const unlistedInstances = all ? instances.entries.filter(({ instance, url, state }) => !shownInstances.has(instance) && !Record.has(bundles, url.href) && isPresenting(state)) : [];
    const unlisted = yield* Effect.forEach(Record.values(Array.groupBy(unlistedInstances, ({ url }) => url.href)), (group) => {
        const [{ name, identifier, url }] = group;
        return Effect.map(catalog.drivenBy(identifier), (drivenBy) => ({ name: name ?? identifier, url, instances: group, drivenBy, opens: [] }));
    });
    const outermost = all
        ? entries.filter(({ url }) => {
              const folders = Array.unfold(new URL('..', url), (folder) => (folder.pathname === '/' ? Option.none() : Option.some([folder.href, new URL('..', folder)] as const)));
              return !folders.some((href) => Record.has(bundles, href));
          })
        : [];
    return {
        ...targetOf(target, instances),
        applications: [...rows.map(({ row, opens, matched }) => ({ ...Struct.pick(row, ['name', 'url', 'drivenBy']), instances: matched, opens })), ...unlisted],
        unreadable: [...Array.getFailures([listedInstances]), ...listings.flatMap(({ unreadable }) => unreadable)],
        ...(all && { installed: installed ? outermost.filter(({ url }) => !listed.has(url.href)).map(Struct.get('name')) : outermost.length }),
    } satisfies ApplicationsResult;
});

// --- [DISPATCH]

const operations = { open, close, list: (options: ApplicationsParameters) => (options.application === undefined ? list(options) : describe(options.application)) };

const applications = Effect.fnUntraced(function* ({ action = 'list', ...options }: ApplicationsParameters) {
    const result: ApplicationsResult = yield* operations[action](options);
    const rows: readonly Pick<Instance, 'instance' | 'state' | 'referenceScope'>[] = [...(result.instances ?? []), ...(result.applications ?? []).flatMap(Struct.get('instances')), ...(result.quit ?? []).map(Struct.get('instance'))];
    yield* Effect.forEach(rows, ({ instance, state, referenceScope }) => ApplicationInterface.issue(instance, references.windows(state), { referenceScope, replace: false }), { discard: true });
    return result;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { applications };
