import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Context, Duration, Effect, Equivalence, Function, HashSet, Number, Option, Predicate, Record, Result, Schema, Stream, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Tool.Success<typeof Tools.applications>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAMES = new Intl.ListFormat('en');
const isWindow = Schema.is(Element.cases.container.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'prompt']));

// --- [SERVICES] ------------------------------------------------------------------------

const Opens = Context.Reference<{ readonly latest: number }>('@rasm/automation-tools/handlers/applications/Opens', { defaultValue: () => ({ latest: 0 }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const aimed = ({ held }: Target, rows: readonly Instance[]) =>
    held.pipe(
        Option.filter(({ instance }) => Record.has(Instance.running(rows), instance)),
        Option.match({ onNone: () => ({}), onSome: ({ instance }) => ({ target: instance }) }),
    );

const presenting = Instance.State.matchOrElse({ running: ({ windows }) => windows.some(({ onScreen, presented, minimized, prompting, kind, title }) => onScreen && presented && !minimized && (prompting || (kind === undefined ? Boolean(title?.trim()) : isWindow(kind)))) }, Function.constFalse);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Applications = {
    run: Effect.fnUntraced(function* ({ action = 'list', application, documents = [], installed = false, activate = false, wait, ...given }: Tool.Parameters<typeof Tools.applications>) {
        return yield* {
            open: Effect.fnUntraced(function* () {
                const [server, handle, { call }] = yield* Effect.all([AutomationClient, Server.Handle, ToolCall]);
                const preferred = Effect.gen(function* () {
                    const bundle = Equivalence.mapInput(Equivalence.String, ({ url }: Installation) => url.href);
                    const listings = yield* Effect.forEach(documents, (document) => Effect.map(server.installationsOpening({ document }), Struct.get('installations')));
                    const defaults = Array.dedupeWith(
                        listings.flatMap((found) => Array.take(found, 1)),
                        bundle,
                    );
                    const every = Array.reduce(Array.drop(listings, 1), Array.flatten(Array.take(listings, 1)), Array.intersectionWith(bundle));
                    return Predicate.isTupleOf(defaults, 1) ? defaults[0].url.href : yield* McpSchema.InvalidParams.make({ message: `application required, documents open by default in ${NAMES.format(defaults.map(Struct.get('name')))}, every document opens in ${NAMES.format(every.map(Struct.get('name')))}` });
                });
                const row = yield* Effect.flatMap(UndefinedOr.match(application, { onUndefined: () => preferred, onDefined: Effect.succeed }), Target.resolve);
                yield* handle.set(Opens, { latest: call });
                const current = handle.get(Opens).pipe(
                    Effect.filterOrFail(
                        ({ latest }) => latest === call,
                        () => AutomationToolsError.of({ _tag: 'TargetPreempted' }, row.name),
                    ),
                );
                const claim = (instance: Instance['instance']) => Effect.andThen(current, Target.set({ row, instance }));
                const starting = Struct.pick(given, ['arguments', 'environment', 'new', 'opening']);
                const request = { url: row.url, documents, ...starting };
                const named = Array.findFirst(yield* SubscriptionRef.get(server.running), (each) => each.instance === application && Instance.isAlive(each) && Array.isReadonlyArrayEmpty(documents) && Array.isReadonlyArrayEmpty(Struct.keys(starting)));
                const opened = yield* Option.match(named, {
                    onSome: ({ instance }) => Effect.succeed({ instance, launched: Option.none<Effect.Success<ReturnType<typeof server.launch>>>() }),
                    onNone: () =>
                        server
                            .launch(request, ({ instance }) => Effect.andThen(Target.hold([Target.Hold.Launching({ instance, name: row.name })]), Effect.ignore(claim(instance), { log: 'Warn', message: 'target not taken at launch' })))
                            .pipe(Effect.map((launched) => ({ instance: launched.instance, launched: Option.some(launched) }))),
                });
                yield* current;
                const front = yield* activate ? Effect.asSome(server.activate({ instance: opened.instance }).pipe(Effect.mapError(AutomationError.normalize), Effect.result)) : Effect.succeedNone;
                const live = yield* claim(opened.instance);
                const targets = yield* Server.use(({ states }) => Stream.runHead(states(Target)));
                const read = yield* InterfaceIndex.read({ row, live }).pipe(Effect.mapError(AutomationError.normalize), Effect.result);
                const launched = {
                    ...Option.match(opened.launched, {
                        onNone: () => ({ created: false, replacedOnDisk: false, failed: [] }),
                        onSome: (begun) => ({ ...Struct.pick(begun, ['created', 'failed']), replacedOnDisk: begun.replacedOnDisk ?? false, ...Option.match(begun.opened, { onNone: () => ({}), onSome: (reply) => ({ reply }) }) }),
                    }),
                    otherAgents: Option.match(targets, { onNone: () => 0, onSome: (held) => Number.max(0, Array.countBy(held, (each) => each.targets(live.instance)) - 1) }),
                };
                return {
                    target: live.instance,
                    launched,
                    ...Option.match(front, { onNone: () => ({}), onSome: (activation) => ({ activation }) }),
                    ...Result.match(read, { onFailure: (failure) => ({ unread: [failure] }), onSuccess: ({ tree }) => ({ tree: { ...tree, elements: tree.elements.flatMap((element) => (element._tag === 'container' && !InterfaceIndex.Kinds.menus(element.kind) ? [{ ...element, children: [] }] : [])) } }) }),
                    ...(yield* Target.condition([live.instance])),
                } satisfies Listed;
            }, Effect.scoped),
            close: Effect.fnUntraced(function* () {
                const [server, handle] = yield* Effect.all([AutomationClient, Server.Handle]);
                const chosen = yield* Option.fromUndefinedOr(application).pipe(Option.map(Target.resolve), Effect.transposeOption);
                const [instances, target] = yield* Effect.all([SubscriptionRef.get(server.running), handle.get(Target)]);
                const found = Option.map(chosen, target.matching(instances));
                const quit = Option.match(found, { onNone: () => Record.values(Instance.running(instances)).filter(({ instance }) => HashSet.has(target.opened, instance)), onSome: Struct.get('matched') });
                return yield* Array.match(quit, {
                    onEmpty: () => {
                        const elsewhere = Option.flatMap(found, ({ foreign }) => Array.head(foreign));
                        return Option.match(chosen, {
                            onNone: () => McpSchema.InvalidParams.make({ message: 'application required, no opened application running' }),
                            onSome: ({ name }) => AutomationError.of({ _tag: 'NotOpen' }, name, { values: Option.match(elsewhere, { onNone: () => ['not running'], onSome: ({ url }) => [`runs from ${url.href}, not opened by you`] }) }),
                        });
                    },
                    onNonEmpty: Effect.fnUntraced(function* (closing) {
                        const bound = wait ?? Duration.infinity;
                        yield* Target.hold(closing.map(({ instance }) => Target.Hold.Quitting({ instance })));
                        const outcomes = yield* Effect.forEach(
                            closing,
                            ({ instance }) => server.quit({ instance, ...Struct.pick(given, ['mode']) }).pipe(Effect.timeoutOrElse({ duration: bound, orElse: () => Effect.fail(new Cause.TimeoutError(`quit unanswered in ${Duration.format(bound)}`)) }), Effect.mapError(AutomationError.normalize), Effect.result),
                            { concurrency: 'unbounded' },
                        );
                        const exited = Array.zipWith(closing, outcomes, ({ instance }, outcome) => (outcome.pipe(Result.getSuccess, Option.exists(Predicate.not(Instance.isAlive))) ? [instance] : [])).flat();
                        const listed = yield* SubscriptionRef.changes(server.running).pipe(
                            Stream.filter((rows) => !exited.some((instance) => Record.has(Instance.running(rows), instance))),
                            Stream.runHead,
                        );
                        const after = Instance.byInstance(Option.getOrElse(listed, Array.empty<Instance>));
                        return {
                            quit: Array.zipWith(closing, outcomes, (each, outcome) => ({
                                instance: { ...each, state: Result.match(outcome, { onSuccess: Struct.get('state'), onFailure: () => Option.match(Record.get(after, each.instance), { onNone: () => each.state, onSome: Struct.get('state') }) }) },
                                outcome: Result.map(outcome, Struct.pick(['released'])),
                            })),
                        } satisfies Listed;
                    }),
                });
            }, Effect.scoped),
            list: () =>
                UndefinedOr.match(application, {
                    onDefined: Effect.fnUntraced(function* (named: string) {
                        const [server, maps, handle, row] = yield* Effect.all([AutomationClient, InterfaceMap.Store, Server.Handle, Target.find(named)]);
                        const [dictionary, mapped, instances, target] = yield* Effect.all([
                            Option.isNone(row.drivenBy) ? Effect.asSome(server.dictionary({ url: row.url }).pipe(Effect.mapError(AutomationError.normalize), Effect.result)) : Effect.succeedNone,
                            maps.read(row.identifier).pipe(Effect.mapError(AutomationError.normalize), Effect.result),
                            SubscriptionRef.get(server.running),
                            handle.get(Target),
                        ]);
                        const opening = Option.flatMap(dictionary, Result.getSuccess).pipe(Option.flatMap(Struct.get('open')));
                        const coverage = mapped.pipe(Result.getOrElse(Record.empty<string, InterfaceMap>), Record.map(Struct.get('coverage')));
                        const unread = [...row.unread, ...(Option.contains(row.scriptable, true) ? dictionary.pipe(Option.flatMap(Result.getFailure), Option.toArray) : []), ...mapped.pipe(Result.getFailure, Option.toArray)];
                        return { ...aimed(target, instances), installation: row, ...Option.match(opening, { onNone: () => ({}), onSome: ({ parameters }) => ({ opening: parameters }) }), maps: coverage, instances: target.matching(instances)(row).matched, unread } satisfies Listed;
                    }),
                    onUndefined: Effect.fnUntraced(function* () {
                        const [catalog, server, handle] = yield* Effect.all([ApplicationCatalog, AutomationClient, Server.Handle]);
                        const [bundles, instances, target, listings, registered] = yield* Effect.all([catalog.byBundle, SubscriptionRef.get(server.running), handle.get(Target), Effect.forEach(documents, (document) => server.installationsOpening({ document })), SubscriptionRef.get(server.installed)]);
                        const entries = Record.values(bundles);
                        const runs = target.matching(instances);
                        const openers = Array.zip(listings, documents).flatMap(([{ installations }, document]) => installations.map(({ url }) => ({ bundle: url.href, document })));
                        const scope = yield* Array.match(documents, {
                            onEmpty: () => Effect.succeed(entries.map((row) => ({ row, opens: Array.empty<URL>() }))),
                            onNonEmpty: (named) =>
                                Effect.fromOption(Option.liftPredicate(Record.values(Record.intersection(Array.groupBy(openers, Struct.get('bundle')), bundles, (found, row) => ({ row, opens: found.map(Struct.get('document')) }))), Array.isReadonlyArrayNonEmpty), () =>
                                    SearchError.of({ subject: `application opening ${NAMES.format(named.map(Struct.get('href')))}`, candidates: entries.map(Struct.get('name')) }),
                                ),
                        });
                        const registeredBundles = new Set(registered.installations.map(({ url }) => url.href));
                        const shown = scope
                            .map(({ row, opens }) => {
                                const { matched } = runs(row);
                                const transient = row.activationPolicy === 'accessory' && !registeredBundles.has(row.url.href);
                                return { row, opens, matched: transient ? matched.filter(({ state }) => presenting(state)) : matched };
                            })
                            .filter(({ opens, matched }) => Array.isReadonlyArrayNonEmpty(opens) || Array.isReadonlyArrayNonEmpty(matched));
                        const listed = new Set(shown.map(({ row }) => row.url.href));
                        const shownInstances = new Set(shown.flatMap(({ matched }) => matched.map(Struct.get('instance'))));
                        const top = entries.filter(({ url }) => !Array.unfold(new URL('..', url), (at) => (at.pathname === '/' ? Option.none() : Option.some([at.href, new URL('..', at)] as const))).some((href) => Record.has(bundles, href)));
                        const claimedBy = ApplicationCatalog.claimant(registered.installations);
                        const visible = Array.isReadonlyArrayEmpty(documents)
                            ? Record.values(
                                  Array.groupBy(
                                      instances.filter(({ instance, url, state }) => !shownInstances.has(instance) && !Record.has(bundles, url.href) && presenting(state)),
                                      ({ url }) => url.href,
                                  ),
                              ).map((instances) => {
                                  const [first] = instances;
                                  return { name: first.name ?? first.identifier, url: first.url, instances, drivenBy: claimedBy(first.identifier), opens: [] };
                              })
                            : [];
                        return {
                            ...aimed(target, instances),
                            applications: [...shown.map(({ row, opens, matched }) => ({ name: row.name, url: row.url, instances: matched, drivenBy: row.drivenBy, opens })), ...visible],
                            ...(Array.isReadonlyArrayEmpty(documents) && {
                                installed: installed
                                    ? top
                                          .values()
                                          .filter(({ url }) => !listed.has(url.href))
                                          .map(Struct.get('name'))
                                          .toArray()
                                    : top.length,
                            }),
                        } satisfies Listed;
                    }),
                }),
        }[action]();
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
