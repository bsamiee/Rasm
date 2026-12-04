import { Call, Report, Row } from '@rasm/agent-report';
import { Format } from '@rasm/format';
import { ApplicationCatalog, ApplicationEntry } from '@rasm/macos-automation/application/catalog';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { ApplicationFailure } from '@rasm/macos-automation/failure';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { Handle, Handles } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/toolkit';
import { Array, ByteSize, Cause, Context, DateTime, Duration, Effect, Equivalence, HashSet, Option, Predicate, Record, Result, Schema, Stream, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { Act } from '#/act';
import { InterfaceIndex } from '#/interface-index';
import { Outline } from '#/outline';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [SERVICES] ------------------------------------------------------------------------

const Opens = Context.Reference<{ readonly latest: number }>('@rasm/application-tools/applications/Opens', { defaultValue: () => ({ latest: 0 }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const unread = (reading: string, { message }: Pick<Error, 'message'>) => `${reading} unread: ${message}`;
const describeInstance = (row: Pick<ApplicationEntry, 'url'>, target: Option.Option<Target>, { instance, url, state }: Pick<Instance, 'instance' | 'url' | 'state'>) => [
    ...Instance.State.match(state, {
        running: ({ status, active, windows, statusItems = Result.succeed(0) }) => [
            ...Instance.State.Status.matchOrElse(status, { responding: Array.empty<string> }, (standing) => [standing._tag, ...Instance.State.Status.facts(standing)]),
            ...(active ? [Outline.say.front] : []),
            ...[[Array.countBy(windows, (window) => window.presented && window.kind !== 'menu'), Outline.noun('window')] as const, [Result.getOrElse(statusItems, () => 0), Outline.noun('statusItem')] as const].flatMap(([amount, noun]) => (amount > 0 ? [Report.format.count(amount, noun)] : [])),
            ...statusItems.pipe(Result.getFailure, Option.toArray).map((failure) => unread(Outline.noun('statusItem').other, failure)),
            ...windows.filter(Struct.get('prompting')).map(({ kind = 'window', container, title }) => `prompting ${Outline.caption(kind, container, title).join(' ')}`),
        ],
        failed: ({ failure }) => [unread('state', failure)],
        exited: Array.empty<string>,
    }),
    ...(url.href === row.url.href ? [] : [`from ${Format.path(url)}`]),
    ...Option.toArray(target)
        .filter((aim) => aim.attaches({ instance, url }))
        .map((aim) => (aim.targets(instance) ? 'target' : 'attached')),
];
const list = Effect.fnUntraced(function* ({ documents = [], installed = false }: Pick<Tool.Parameters<typeof Tools.applications>, 'documents' | 'installed'>) {
    const [{ entries: offered }, server, handle] = yield* Effect.all([ApplicationCatalog, AutomationClient, Handle]);
    const [entries, instances, target, listings] = yield* Effect.all([offered, SubscriptionRef.get(server.running), handle.get(Target), Effect.forEach(documents, (document) => server.installationsOpening({ document }), { concurrency: 'unbounded' })]);
    const [bundles, runs] = [ApplicationEntry.byBundle(entries), ApplicationEntry.instancesOf(instances, target)];
    const repeated = Record.filter(Array.groupBy(entries, Struct.get('name')), (alike) => alike.length > 1);
    const name = (row: ApplicationEntry) => Format.quoted(Record.has(repeated, row.name) ? `${row.name} at ${Format.path(row.url)}` : row.name);
    const openers = Array.zip(listings, documents).flatMap(([{ installations }, document]) => installations.map(({ url }) => ({ bundle: url.href, document: Format.quoted(Format.path(document)) })));
    const scope = Array.match(documents, {
        onEmpty: () => entries.map((row) => ({ row, opens: Array.empty<string>() })),
        onNonEmpty: () => Record.values(Record.intersection(Array.groupBy(openers, Struct.get('bundle')), bundles, (found, row) => ({ row, opens: [`opens ${Report.format.list(found.map(Struct.get('document')))}`] }))),
    });
    const [own, driven] = Array.partition(
        scope.map((each) => ({ ...each, matched: runs(each.row).matched })).filter(({ opens, matched }) => Array.isReadonlyArrayNonEmpty(opens) || Array.isReadonlyArrayNonEmpty(matched)),
        (each) => Option.match(each.row.drivenBy, { onNone: () => Result.succeed(each), onSome: ({ server: owner }) => Result.fail({ owner, row: each.row }) }),
    );
    const shown = new Set([...own, ...driven].map(({ row }) => row.url.href));
    const top = entries.filter(({ url }) => !Array.unfold(new URL('..', url), (at) => (at.pathname === '/' ? Option.none() : Option.some([at.href, new URL('..', at)] as const))).some((href) => Record.has(bundles, href)));
    const rest = installed ? new Row({ head: ['installed'], value: Report.format.list(top.filter(({ url }) => !shown.has(url.href)).map(name)) }) : new Row({ head: ['installed'], value: Report.format.count(top.length), call: Call.of(Tools.applications, { installed: true }) });
    if (Array.isReadonlyArrayNonEmpty(documents) && shown.size === 0) {
        return yield* new Cause.NoSuchElementError(Report.text(new Report({ rows: [new Row({ head: ['documents'], value: Report.format.list(documents.map((document) => Format.quoted(Format.path(document)))), facts: ['no listed opener'] })] })));
    }
    return new Report({
        rows: [
            ...own.map(({ row, opens, matched }) => new Row({ head: [name(row)], facts: [...Array.take(matched, 1).flatMap((each) => describeInstance(row, Option.some(target), each)), ...opens] })),
            ...Record.collect(Array.groupBy(driven, Struct.get('owner')), (owner, claimed) => new Row({ head: ['driven by', owner], value: Report.format.list(claimed.map(({ row }) => name(row))) })),
            ...(Array.isReadonlyArrayEmpty(documents) ? [rest] : []),
        ],
    });
});
const describe = Effect.fnUntraced(function* (given: string) {
    const [server, maps, handle, row] = yield* Effect.all([AutomationClient, InterfaceMap.Store, Handle, Target.find(given)]);
    const [dictionary, mapped, instances, target, now] = yield* Effect.all([Effect.result(server.dictionary({ url: row.url })), Effect.result(maps.read(row.identifier)), SubscriptionRef.get(server.running), handle.get(Target), DateTime.now]);
    const identity = Record.getSomes({ product: Option.liftPredicate(row.product, (code) => code !== row.identifier), channel: row.channel, version: row.version, build: Option.filter(row.build, (build) => !Option.contains(row.version, build)) });
    const facts = Record.map<string, Option.Option<unknown>, unknown>(
        {
            path: Option.some(Format.path(row.url)),
            activationPolicy: Option.liftPredicate(row.activationPolicy, (policy) => policy !== 'regular'),
            ...Struct.pick(row, ['scriptable', 'multipleInstancesProhibited', 'urlSchemes']),
            quarantine: Option.map(row.quarantine, Struct.evolve({ timeStamp: UndefinedOr.map(DateTime.formatIso) })),
            documents: Option.map(row.documentTypes, (types) => types.flatMap(Struct.get('extensions'))),
            openTakes: Option.map(Option.flatMap(Result.getSuccess(dictionary), Struct.get('open')), ({ parameters }) => parameters.map(Struct.get('name'))),
            appIntents: Option.map(row.appIntents, (intents) =>
                intents.map(({ identifier, title = identifier, openAppWhenRun, parameters }) => ({ intent: title, opensApplication: openAppWhenRun, takes: parameters.map(Struct.get('name')), optional: parameters.filter(Struct.get('isOptional')).map(Struct.get('name')) })),
            ),
        },
        Option.getOrUndefined,
    );
    const failures = { installation: row.unread ?? [], 'scripting dictionary': Option.toArray(Option.filter(Result.getFailure(dictionary), () => Option.contains(row.scriptable, true))), map: mapped.pipe(Result.getFailure, Option.toArray) };
    const languages = Result.getOrElse(mapped, Record.empty<string, InterfaceMap>);
    const { matched } = ApplicationEntry.instancesOf(instances, target)(row);
    return new Report({
        rows: [
            new Row({ head: [row.name], facts: [...Record.collect(identity, (key, value) => `${key} ${value}`), ...Option.toArray(row.drivenBy).map(({ server: owner }) => `driven by ${owner}`)] }),
            ...Report.of(facts).rows,
            ...Record.collect(failures, (reading, failed) => failed.map((failure) => new Row({ head: [unread(reading, failure)] }))).flat(),
            ...Record.collect(languages, (language, { coverage: { containers, earlier, openers } }) => {
                const kinds = Record.toEntries(containers).flatMap(([kind, amount]) => (Schema.is(Element.cases.container.fields.kind)(kind) ? [Report.format.count(amount, Outline.noun(kind))] : []));
                const gaps = [[earlier, { other: 'of earlier builds' }] as const, [openers.length, { one: 'opener never seen open', other: 'openers never seen open' }] as const].flatMap(([amount, noun]) => (amount > 0 ? [Report.format.count(amount, noun)] : []));
                return new Row({ head: ['map', ...(Record.size(languages) > 1 ? [language] : [])], value: Report.format.list(kinds), facts: gaps });
            }),
            ...matched.map((each) => {
                const usage = Array.fromNullishOr(each.usage).flatMap(
                    Result.match({
                        onFailure: (failure) => [unread('usage', failure)],
                        onSuccess: ({ footprint, peakFootprint, neuralFootprint, user, system }) => [
                            `memory ${Report.format.bytes(footprint)}`,
                            `peak memory ${Report.format.bytes(peakFootprint)}`,
                            ...(ByteSize.isZero(neuralFootprint) ? [] : [`neural engine memory ${Report.format.bytes(neuralFootprint)}`]),
                            `processor time ${Report.format.duration(Duration.sum(user, system))}`,
                        ],
                    }),
                );
                return new Row({ head: [each.state._tag], facts: [...describeInstance(row, Option.some(target), each), ...usage, ...Array.fromNullishOr(each.launchDate).map((launched) => `up ${Report.format.duration(DateTime.distance(launched, now))}`)] });
            }),
        ],
    });
});
const open = Effect.fnUntraced(function* (application: string | undefined, { documents = [], activate = false, ...given }: Pick<Tool.Parameters<typeof Tools.applications>, 'documents' | 'activate' | 'arguments' | 'environment' | 'new' | 'opening'>) {
    const [server, handle, { call }] = yield* Effect.all([AutomationClient, Handle, ToolCall]);
    const preferred = Effect.gen(function* () {
        const bundle = Equivalence.mapInput(Equivalence.String, ({ url }: Installation) => url.href);
        const listings = yield* Effect.forEach(documents, (document) => Effect.map(server.installationsOpening({ document }), Struct.get('installations')), { concurrency: 'unbounded' });
        const defaults = Array.dedupeWith(
            listings.flatMap((found) => Array.take(found, 1)),
            bundle,
        );
        const every = Array.reduce(Array.drop(listings, 1), Array.flatten(Array.take(listings, 1)), Array.intersectionWith(bundle));
        return Predicate.isTupleOf(defaults, 1) ? defaults[0].url.href : yield* new Cause.IllegalArgumentError(Report.text(Report.of({ application: 'required', defaults: defaults.map(Struct.get('name')), opensEveryDocument: every.map(Struct.get('name')) })));
    });
    const row = yield* Effect.flatMap(UndefinedOr.match(application, { onUndefined: () => preferred, onDefined: Effect.succeed }), Target.resolve);
    yield* handle.set(Opens, { latest: call });
    const claim = (instance: Instance['instance']) => Effect.flatMap(handle.get(Opens), ({ latest }) => Effect.when(Target.set({ row, instance }), Effect.succeed(latest === call)));
    const launched = yield* server
        .launch({ url: row.url, documents, ...Struct.pick(given, ['arguments', 'environment', 'new', 'opening']) }, ({ instance }) => Effect.andThen(Target.hold([Target.Hold.Launching({ instance, name: row.name })]), Effect.ignore(claim(instance), { log: 'Warn', message: 'target not taken at launch' })))
        .pipe(Effect.catchIf(Schema.is(ApplicationFailure), (failure) => new Cause.UnknownError(failure, Report.text(new Report({ rows: [new Row({ head: [failure.message] })], ...Option.getOrUndefined(Option.map(Option.fromUndefinedOr(Act.remedies(row.name)[failure.reason]), (next) => ({ next }))) })))));
    const verb = launched.created ? launched._tag : 'reopened';
    const front = yield* Effect.when(Effect.result(server.activate({ instance: launched.instance })), Effect.succeed(activate));
    const live = yield* Effect.fromOption(yield* claim(launched.instance), () => new Cause.NoSuchElementError(Report.text(new Report({ rows: [new Row({ head: [row.name, verb], facts: ['target taken by later open'], call: Target.open(row.name) })] }))));
    const targets = yield* Handles.use(({ states }) => Stream.runHead(states(Target)));
    const { active, windowed } = Instance.State.matchOrElse(live.state, { running: (state) => ({ active: state.active, windowed: state.windows.some(({ kind }) => kind !== 'menu') }) }, () => ({ active: false, windowed: false }));
    const viewing = windowed ? { call: Call.of(Tools.view, { of: 'all' }) } : {};
    const before = yield* InterfaceIndex.lastOf(live.instance);
    const outline = yield* InterfaceIndex.read({ row, live }).pipe(
        Effect.flatMap((read) => {
            const shown = read.tree.elements.flatMap((element) => (element._tag === 'container' && element.kind !== 'menuBar' && element.kind !== 'menu' ? [element] : []));
            const changed = Option.map(before, (last) => Outline.changes(last, read, new Set()));
            const fresh = new Set(Option.getOrElse(changed, Array.empty<Row>).flatMap(({ head }) => Array.take(head, 1)));
            const kept = shown.filter(({ kind, ref }) => !fresh.has(InterfaceIndex.refer(kind, ref))).map(({ kind, ref, title }) => new Row({ head: Outline.caption(kind, ref, title) }));
            const bare = new Row({ head: ['windows'], value: 'none shown', ...viewing });
            return Array.isReadonlyArrayEmpty(shown) ? Effect.succeed([bare]) : Option.match(changed, { onNone: () => Effect.fromResult(Outline.render(InterfaceIndex.narrow(read, shown))), onSome: (lines) => Effect.succeed([...kept, ...lines]) });
        }),
        Effect.catch((error) => Effect.succeed([new Row({ head: [unread('interface', error)], ...viewing })])),
    );
    const lead = yield* Outline.subject(row.name, live, {
        verb: active ? verb : `${verb} behind`,
        facts: [
            ...Option.toArray(front).flatMap(Result.match({ onFailure: ({ message }) => [message], onSuccess: Instance.ActivationState.matchOrElse({ foreground: Array.empty<string> }, ({ _tag }) => [`activate ${_tag}`]) })),
            ...(live.url.href === row.url.href ? [] : [`from ${Format.path(live.url)}`]),
            ...(launched.replacedOnDisk === true ? ['replaced on disk since launch'] : []),
            ...(Array.countBy(Option.getOrElse(targets, Array.empty<Target>), (each) => each.targets(live.instance)) > 1 ? ['also driven by another agent'] : []),
        ],
    });
    const failures = launched.failed.map(({ message }) => new Row({ head: [message] }));
    return new Report({ rows: [...lead, ...failures, ...Report.of({ openCommand: Option.getOrUndefined(launched.opened) }).rows, ...outline] });
}, Effect.scoped);
const close = Effect.fnUntraced(function* (application: string | undefined, { wait, ...given }: Pick<Tool.Parameters<typeof Tools.applications>, 'wait' | 'mode'>) {
    const [server, handle] = yield* Effect.all([AutomationClient, Handle]);
    const [instances, target, chosen] = yield* Effect.all([SubscriptionRef.get(server.running), handle.get(Target), Effect.transposeOption(Option.map(Option.fromUndefinedOr(application), Target.resolve))]);
    const found = Option.map(chosen, ApplicationEntry.instancesOf(instances, target));
    const quit = Option.match(found, { onNone: () => Record.values(Instance.running(instances)).filter(({ instance }) => HashSet.has(target.opened, instance)), onSome: Struct.get('matched') });
    if (Array.isReadonlyArrayEmpty(quit)) {
        const elsewhere = Option.flatMap(found, ({ foreign }) => Array.head(foreign));
        const moved = Option.zipWith(chosen, elsewhere, ({ name }, { url }) => new Row({ head: [name, 'runs from', Format.path(url)], facts: ['not opened by you'], call: Call.of(Tools.applications, { action: 'close', application: Format.path(url) }) }));
        const stopped = Option.map(chosen, ({ name }) => new Row({ head: [name, 'not running'] }));
        const refusal = Option.getOrElse(Option.firstSomeOf([moved, stopped]), () => new Row({ head: ['application'], value: 'required', facts: ['no opened application running'] }));
        return yield* new Cause.NoSuchElementError(Report.text(new Report({ rows: [refusal] })));
    }
    const bound = UndefinedOr.match(wait, { onUndefined: () => Duration.infinity, onDefined: Duration.seconds });
    yield* Target.hold(quit.map(({ instance }) => Target.Hold.Quitting({ instance })));
    const outcomes = yield* Effect.forEach(quit, ({ instance }) => Effect.result(Effect.timeoutOption(server.quit({ instance, ...Struct.pick(given, ['mode']) }), bound)), { concurrency: 'unbounded' });
    const exited = Array.zipWith(quit, outcomes, ({ instance }, outcome) => ({ instance, outcome })).flatMap(({ instance, outcome }) =>
        outcome.pipe(
            Result.getSuccess,
            Option.flatten,
            Option.exists(({ state }) => Instance.State.isAnyOf(['exited'])(state)),
        )
            ? [instance]
            : [],
    );
    const listed = yield* SubscriptionRef.changes(server.running).pipe(
        Stream.filter((rows) => !exited.some((instance) => Record.has(Instance.running(rows), instance))),
        Stream.runHead,
    );
    const after = Instance.byInstance(Option.getOrElse(listed, Array.empty<Instance>));
    return new Report({
        rows: Array.zipWith(quit, outcomes, (each, outcome) => {
            const [name, row] = [each.name ?? each.identifier, Option.getOrElse(chosen, () => each)];
            const state = outcome.pipe(
                Result.getSuccess,
                Option.flatten,
                Option.map(Struct.get('state')),
                Option.orElse(() => Option.map(Record.get(after, each.instance), Struct.get('state'))),
            );
            const sheet = Option.flatMap(state, Instance.State.matchOrElse({ running: ({ windows }) => Array.findFirst(windows, ({ prompting }) => prompting) }, Option.none));
            const targeted = target.targets(each.instance);
            const answer = Option.map(sheet, ({ kind = 'window', container }) => (targeted && container !== undefined ? Call.of(Tools.inspect, { in: InterfaceIndex.refer(kind, container) }) : Target.open(name)));
            return new Row({
                head: [name, ...Option.toArray(Option.map(state, Struct.get('_tag')))],
                facts: [
                    ...Result.match(outcome, {
                        onFailure: ({ message }) => [message],
                        onSuccess: Option.match({ onNone: () => [`quit unanswered ${Report.format.duration(bound)}`], onSome: ({ released }) => Array.fromNullishOr(released).map(({ message }) => message) }),
                    }),
                    ...Option.toArray(state).flatMap((now) => describeInstance(row, Option.none(), { ...Struct.pick(each, ['instance', 'url']), state: now })),
                ],
                ...Option.getOrUndefined(Option.map(answer, (call) => ({ call }))),
            });
        }),
    });
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Applications = {
    run: Effect.fnUntraced(function* ({ action = 'list', application, ...given }: Tool.Parameters<typeof Tools.applications>) {
        const [{ attached }, entries] = yield* Effect.all([Handle.use((handle) => handle.get(Target)), ApplicationCatalog.use(Struct.get('entries'))]);
        const [named = application] = Record.keys(Record.filter(ApplicationEntry.byBundle(entries), (row, bundle) => HashSet.has(attached, bundle) && application !== undefined && ApplicationEntry.names(row, application)));
        return yield* { open: () => open(named, given), close: () => close(named, given), list: () => UndefinedOr.match(named, { onDefined: describe, onUndefined: () => list(given) }) }[action]();
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
