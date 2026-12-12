import { type UserInfo, userInfo } from 'node:os';
import { join, parse } from 'node:path';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Array, Context, Data, DateTime, Duration, Effect, Equal, Filter, Function, HashMap, Layer, Number, Optic, Option, Order, Predicate, RcMap, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, String, Struct, SubscriptionRef, SynchronizedRef } from 'effect';
import { SqlClient } from 'effect/sql';
import { Action } from '#/action';
import { Instance } from '#/application/instance';
import { AutomationClient } from '#/client.node';
import { InterfaceDescription } from '#/interface/description';
import { Element } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

type Watched = Pick<typeof Instance.Watched.Type, 'instance' | 'identifier' | 'language'>;
type Storage = Effect.Services<ReturnType<typeof InterfaceMap.read>> | typeof Engine.Writes.Identifier;
type Change = Data.TaggedEnum<{
    Appeared: { readonly at: string };
    Changed: { readonly at: string };
    Relabeled: { readonly at: string; readonly from: Option.Option<string>; readonly to: Option.Option<string> };
    Retired: { readonly at: string };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const HISTORY = { builds: 8, openers: 4 } as const;
const RETIREMENT = { misses: 3, revisions: 2, builds: 2 } as const;
const WORD_CHAR = /[\p{L}\p{M}\p{N}]/u;

// --- [MODELS] --------------------------------------------------------------------------

const isProven = Schema.is(Action.Outcome.fields.outcomes.value.success.fields.proof.pick(['accepted', 'change', 'value', 'scrollLimit']));
const Remembered = Element.Observation.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt', 'menuBar', 'statusItem', 'menu']);
const isRemembered = Schema.is(Remembered);
const isSameShape = Schema.toEquivalence(Element.ControlDescriptor.mapFields(Struct.omit(['label', 'options', 'opens'])));
const isAlike = Schema.toEquivalence(Element.ControlDescriptor.mapFields(Struct.pick(['parent', 'role', 'kind', 'help'])));
class Stats extends Schema.Opaque<Stats>()(
    Schema.Struct({
        seen: Schema.Natural,
        missed: Schema.Natural.pipe(Schema.overrideToEquivalence(() => Function.constTrue)),
        first: Schema.DateTimeUtcFromString,
        last: Schema.DateTimeUtcFromString.pipe(Schema.overrideToEquivalence(() => Function.constTrue)),
        revision: Schema.DateTimeUtcFromString,
        since: Schema.OptionFromOptionalKey(Schema.String),
        verified: Schema.OptionFromOptionalKey(Schema.String),
        persistent: Schema.Boolean,
        unexplained: Schema.Array(Schema.DateTimeUtcFromString),
    }),
) {}
const entry = <Atoms extends Schema.Top>(atoms: Atoms) =>
    Schema.Struct({
        container: Schema.Struct({
            kind: Remembered,
            ...Struct.pick(Element.Observation.fields, ['title', 'modal', 'layer', 'size', 'default', 'cancel', 'close']),
            openers: Schema.Array(Schema.Struct({ ...Element.Opener.fields, stats: Stats })),
            stats: Stats,
            scopes: Schema.Array(Schema.Struct({ at: Stats.fields.last, atoms })),
        }),
        controls: Schema.Record(
            Element.Locator,
            Schema.Struct({
                ...Struct.omit(Element.ControlDescriptor.fields, ['options']),
                options: Schema.OptionFromOptionalKey(Schema.Union([Schema.Array(Schema.String), Schema.Struct({ count: Schema.Natural })])),
                frame: Schema.OptionFromOptionalKey(Element.Frame),
                value: Schema.OptionFromOptionalKey(Element.Value),
                presence: Schema.OptionFromOptionalKey(Schema.Struct({ present: atoms, absent: atoms })),
                stats: Stats,
                retired: Schema.OptionFromOptionalKey(Schema.String),
                route: Schema.OptionFromOptionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), passed: Schema.OptionFromOptionalKey(Action.Route.Kind), failed: Schema.Array(Action.Route.Kind) })),
            }),
        ),
    });
class Entry extends Schema.Opaque<Entry>()(Element.Condition.pipe(Schema.Array, entry)) {}
class Coverage extends Schema.Opaque<Coverage>()(Schema.Struct({ containers: Schema.Record(Schema.String, Schema.Natural), earlier: Schema.Natural, unopened: Schema.Natural })) {}
class ApplicationState extends Schema.Opaque<ApplicationState>()(
    Schema.Struct({
        builds: Schema.Array(Schema.String),
        options: Schema.Record(Schema.String, Schema.Array(Schema.Tuple([InterfaceDescription.LocatorPath, Element.cases.option.mapFields(Struct.omit(['_tag', 'ref', 'children']))]))).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        cursors: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Natural))).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
) {}
const Interned = Schema.Struct({ conditions: Schema.Array(Element.Condition), ...Schema.Natural.pipe(Schema.Array, entry).fields }).pipe(
    Schema.decodeTo(Schema.toType(Entry), {
        decode: SchemaGetter.transformEffect((interned, options) => {
            const { conditions, container, controls } = interned;
            const resolve = (atoms: readonly number[]) => Option.all(atoms.map((at) => Array.get(conditions, at)));
            return Option.all({
                scopes: Option.all(container.scopes.map((scope) => Option.map(resolve(scope.atoms), (atoms) => ({ ...scope, atoms })))),
                controls: Option.all(
                    Record.map(controls, (control) =>
                        Option.match(control.presence, {
                            onNone: () => Option.some({ ...control, presence: Option.none() }),
                            onSome: (presence) => Option.map(Option.all(Record.map(presence, resolve)), (resolved) => ({ ...control, presence: Option.some(resolved) })),
                        }),
                    ),
                ),
            }).pipe(
                Option.map(({ scopes, controls: resolved }) => ({ container: { ...container, scopes }, controls: resolved })),
                Effect.fromOption(() => new SchemaIssue.InvalidValue({ message: `condition index out of bounds (length ${conditions.length})` }, interned, options)),
            );
        }),
        encode: SchemaGetter.transform(({ container, controls }) => {
            const conditions = Array.dedupe([...container.scopes.flatMap(Struct.get('atoms')), ...Array.getSomes(Record.values(controls).map(Struct.get('presence'))).flatMap(({ present, absent }) => [...present, ...absent])]);
            const positions = HashMap.fromIterable(conditions.map((atom, at) => [atom, at] as const));
            const place = Array.map((atom: typeof Element.Condition.Type) => HashMap.getUnsafe(positions, atom));
            return {
                conditions,
                container: { ...container, scopes: container.scopes.map((scope) => ({ ...scope, atoms: place(scope.atoms) })) },
                controls: Record.map(controls, (control) => ({ ...control, presence: Option.map(control.presence, Struct.evolve({ present: place, absent: place })) })),
            };
        }),
    }),
);
const applications = Table.make(
    'applications',
    {
        bundle: Schema.String,
        language: Schema.String,
        body: Schema.fromJsonString(ApplicationState),
    },
    { key: ['bundle', 'language'], documents: { body: [] } },
);
const containers = Table.make('containers', { ...Struct.pick(applications.schema.fields, ['bundle', 'language']), locator: Element.Locator, body: Schema.fromJsonString(Interned) }, { key: ['bundle', 'language', 'locator'], documents: { body: [Schema.fromJsonString(Entry)] } });

const Change = Data.taggedEnum<Change>();

class InterfaceMap extends Data.Class<{ readonly application: ApplicationState; readonly containers: Readonly<Record<string, Entry>> }> {
    // --- [LOOKUPS]

    static readonly #known = Function.memoize(({ application, containers: held }: InterfaceMap) => {
        const build = Array.head(application.builds);
        const current = Record.filter(held, ({ container }) => Equal.equals(container.stats.verified, build));
        const labels = Record.values(current)
            .filter(({ container }) => container.kind === 'menu')
            .flatMap(({ controls }) => Record.values(controls))
            .flatMap(({ label, retired }) =>
                label.pipe(
                    Option.filter(({ source }) => source !== 'recognized' && Option.isNone(retired)),
                    Option.toArray,
                ),
            )
            .map(Struct.get('text'));
        return Record.isEmptyRecord(held) ? Option.none() : Option.some({ build, containers: Record.keys(current), labels: Array.dedupe(labels) });
    });
    static readonly #survey = Function.memoize(({ application, containers: held }: InterfaceMap) => {
        const build = Array.head(application.builds);
        const current = Record.filter(held, ({ container }) => Equal.equals(build, container.stats.verified));
        const unopened = Record.toEntries(current).flatMap(([container, { controls }]) =>
            Record.keys(
                Record.filter(
                    controls,
                    ({ retired, opens, label, kind, options }) =>
                        Option.isNone(retired) &&
                        ((kind === 'choice' && Option.isNone(options)) ||
                            Option.match(opens, {
                                onSome: (target) => !Record.has(held, target),
                                onNone: () => Option.exists(label, ({ text }) => text.endsWith('…') || text.endsWith('...')),
                            })),
                ),
            ).map((control) => ({ container, control })),
        );
        const coverage: Coverage = {
            containers: Record.map(
                Array.groupBy(Record.values(current), ({ container }): string => container.kind),
                Array.length,
            ),
            earlier: Record.size(held) - Record.size(current),
            unopened: unopened.length,
        };
        return { coverage, unopened };
    });
    static readonly #byOpener = Function.memoize(({ containers: held }: InterfaceMap) => Record.fromEntries(Record.toEntries(held).flatMap(([locator, stored]) => (stored.container.kind === 'menu' ? stored.container.openers.map(({ control }) => [control, { locator, entry: stored }] as const) : []))));

    get known() {
        return InterfaceMap.#known(this);
    }

    get coverage() {
        return InterfaceMap.#survey(this).coverage;
    }

    get unopened() {
        return InterfaceMap.#survey(this).unopened;
    }

    menu(opener: string) {
        return Option.filter(Record.get(InterfaceMap.#byOpener(this), opener), ({ entry: { container } }) => Equal.equals(Array.head(this.application.builds), container.stats.verified));
    }

    route({ container, control }: typeof Element.Opener.Type) {
        return Record.get(this.containers, container).pipe(
            Option.flatMap(({ controls }) => Record.get(controls, control)),
            Option.flatMap(({ route }) => Option.filter(route, ({ build }) => Equal.equals(Array.head(this.application.builds), build))),
            Option.flatMap(Struct.get('passed')),
        );
    }

    cursor(digest: string) {
        return Option.flatMap(Array.head(this.application.builds), (build) => Option.flatMap(Record.get(this.application.cursors, build), Record.get(digest)));
    }

    // --- [OPERATIONS]

    static readonly empty = new InterfaceMap({ application: { builds: [], options: {}, cursors: {} }, containers: {} });

    observe(read: typeof Element.Observation.Type, user: Pick<UserInfo<string>, 'username' | 'homedir'>): readonly [readonly Change[], InterfaceMap] {
        return Option.match(Option.liftPredicate(read.kind, isRemembered), {
            onNone: () => [[], this],
            onSome: (kind) => {
                const { build, container, opened } = read;
                const hide = Array.match(
                    Array.sortWith(
                        [
                            ...read.documents.flatMap((path) => {
                                const { base, name } = parse(path);
                                return [path, base, name];
                            }),
                            user.homedir,
                            user.username,
                        ].filter(String.isNonEmpty),
                        String.length,
                        Order.flip(Order.Number),
                    ),
                    {
                        onEmpty: () => Function.identity<string>,
                        onNonEmpty: (terms) => {
                            const term = new RegExp(`(?<!${WORD_CHAR.source})(?:${terms.map(RegExp.escape).join('|')})(?!${WORD_CHAR.source})`, 'gu');
                            return (text: string) => text.replaceAll(term, (found) => (found === user.homedir ? '~' : '<private>'));
                        },
                    },
                );
                const hideValue = (value: typeof Element.Value.Type) => (Predicate.isString(value) ? hide(value) : value);
                const scope: (typeof Element.Observation.Type)['conditions'] = read.conditions.map(Element.Condition.matchOrElse({ value: (atom) => ({ ...atom, value: hideValue(atom.value) }) }, Function.identity));
                const application = build.pipe(
                    Option.filter((newest) => !Option.contains(Array.head(this.application.builds), newest)),
                    Option.match({ onNone: () => this.application, onSome: (newest) => ({ ...this.application, builds: Array.take(Array.union([newest], this.application.builds), HISTORY.builds) }) }),
                );
                const held = Record.get(this.containers, container);
                const { controls: stored, container: last } = Option.getOrElse(held, (): Pick<Entry, 'controls'> & { readonly container: Pick<Entry['container'], 'openers' | 'scopes'> } => ({ controls: {}, container: { openers: [], scopes: [] } }));
                const cause = Option.filter(read.opener, () => !Option.exists(held, (prior) => DateTime.isLessThanOrEqualTo(opened, prior.container.stats.revision)));
                const record = Option.match({
                    onNone: (): Stats => ({ seen: 1, missed: 0, first: read.at, last: read.at, revision: opened, since: build, verified: build, persistent: false, unexplained: [] }),
                    onSome: (prior: Stats): Stats => ({ ...prior, seen: prior.seen + (DateTime.isGreaterThan(opened, prior.revision) ? 1 : 0), last: read.at, revision: DateTime.max(prior.revision, opened), verified: build }),
                });
                const carried = Array.match(Record.toEntries(Record.filter(read.controls, ({ positional }, locator) => positional && !Record.has(stored, locator))), {
                    onEmpty: () => stored,
                    onNonEmpty: (arrivals) => {
                        const left = Array.getSomes(
                            Record.collect(stored, (from, control) =>
                                control.frame.pipe(
                                    Option.filter(() => control.positional && Option.isNone(control.retired) && !Record.has(read.controls, from) && !Equal.equals(control.stats.verified, build)),
                                    Option.map((frame) => ({ from, control, frame })),
                                ),
                            ),
                        );
                        const renamed = arrivals.reduce(
                            (taken, [locator, shape]) =>
                                Option.match(Record.get(read.layout, locator), {
                                    onNone: () => taken,
                                    onSome: ([[x, y], [width, height]]) => {
                                        const hidden = { ...shape, help: Option.map(shape.help, hide) };
                                        const nearest = Array.min(Order.mapInput(Order.Number, ({ frame: [[x1, y1]] }: (typeof left)[number]) => (x1 - x) ** 2 + (y1 - y) ** 2));
                                        return Array.match(
                                            left.filter(({ from, control, frame: [[x1, y1], [w1, h1]] }) => x1 < x + width && x < x1 + w1 && y1 < y + height && y < y1 + h1 && !HashMap.has(taken, from) && isAlike(control, hidden)),
                                            { onEmpty: () => taken, onNonEmpty: (near) => HashMap.set(taken, nearest(near).from, locator) },
                                        );
                                    },
                                }),
                            HashMap.empty<string, string>(),
                        );
                        return Record.mapKeys(stored, (from) => renamed.pipe(HashMap.get(from), Option.getOrElse(Function.constant(from))));
                    },
                });
                const seen = Record.map(read.controls, (shape, locator): Entry['controls'][string] => {
                    const before = Record.get(carried, locator);
                    return {
                        ...shape,
                        label: Option.map(shape.label, (label) => ({ ...label, text: hide(label.text) })),
                        help: Option.map(shape.help, hide),
                        options: Option.map(shape.options, (raw) => {
                            const listed = raw.map(hide);
                            return Option.exists(before, ({ options, stats }) => Option.exists(options, (prior) => !Equal.equals(prior, listed) && (!Array.isArray(prior) || Equal.equals(stats.verified, build)))) ? { count: listed.length } : listed;
                        }),
                        opens: Option.orElse(shape.opens, () => Option.flatMap(before, Struct.get('opens'))),
                        frame: Record.get(read.layout, locator),
                        value: Option.map(Record.get(read.values, locator), hideValue),
                        presence: before.pipe(Option.flatMap(Struct.get('presence')), Option.map(Struct.evolve({ present: Array.union(scope) }))),
                        stats: before.pipe(
                            Option.map(({ stats, retired }) => (Option.isSome(retired) ? { ...stats, persistent: true } : stats)),
                            record,
                        ),
                        retired: Option.none(),
                        route: Option.flatMap(before, Struct.get('route')),
                    };
                });
                const recent = Array.take(application.builds, RETIREMENT.builds);
                const scopes = Map.groupBy(last.scopes, (reading) => DateTime.toEpochMillis(reading.at));
                const [lasting, retiring] = Record.partition(
                    Record.filter(carried, ({ retired }, locator) => !Record.has(read.controls, locator) && !Option.exists(retired, (under) => !recent.includes(under))),
                    (control) =>
                        Option.match(
                            Option.liftPredicate(control, ({ retired }) => !read.truncated && Option.isNone(retired)),
                            {
                                onNone: () => Result.succeed(control),
                                onSome: ({ presence, stats }) => {
                                    const seeded = Option.getOrElse(presence, () => ({ present: (scopes.get(DateTime.toEpochMillis(stats.last)) ?? []).flatMap(Struct.get('atoms')), absent: [] }));
                                    const explained = Array.difference(scope, seeded.present).some((atom) => seeded.present.some((prior) => prior._tag === atom._tag && (prior._tag !== 'value' || atom._tag !== 'value' || prior.at === atom.at)));
                                    const unexplained = explained ? stats.unexplained : Array.take(Array.prepend(stats.unexplained, opened), RETIREMENT.misses);
                                    const missed = { ...control, presence: Option.some(explained ? { ...seeded, absent: Array.union(seeded.absent, scope) } : seeded), stats: { ...stats, missed: stats.missed + 1, unexplained } };
                                    return !explained && (!Equal.equals(stats.verified, build) || (!stats.persistent && unexplained.length >= RETIREMENT.misses && Array.dedupe(unexplained).length >= RETIREMENT.revisions)) ? Result.fail({ ...missed, retired: build }) : Result.succeed(missed);
                                },
                            },
                        ),
                );
                const controls = { ...seen, ...lasting, ...(Option.isNone(build) ? {} : retiring) };
                const next: InterfaceMap['containers'] = {
                    ...this.containers,
                    [container]: {
                        container: {
                            kind,
                            ...Struct.pick(read, ['modal', 'layer', 'size', 'default', 'cancel', 'close']),
                            title: Option.map(read.title, hide),
                            openers: Option.match(cause, {
                                onNone: () => last.openers,
                                onSome: (by) => {
                                    const [prior, others] = Array.partition(last.openers, (opener) => (opener.container === by.container && opener.control === by.control ? Result.succeed(opener.stats) : Result.fail(opener)));
                                    return Array.take([{ ...by, stats: record(Array.head(prior)) }, ...others], HISTORY.openers);
                                },
                            }),
                            stats: held.pipe(
                                Option.map((prior) => prior.container.stats),
                                record,
                            ),
                            scopes: [{ at: read.at, atoms: scope }, ...last.scopes.filter(({ at }) => Record.some(controls, ({ presence, retired, stats }) => Option.isNone(presence) && Option.isNone(retired) && Equal.equals(stats.last, at)))],
                        },
                        controls,
                    },
                };
                const linked = Option.flatMap(cause, (by) => {
                    const opens = Optic.id<InterfaceMap['containers']>().at(by.container).key('controls').at(by.control).key('opens');
                    return opens.getResult(next).pipe(
                        Option.getSuccess,
                        Option.filter((known) => by.container !== container && !Option.contains(known, container)),
                        Option.map(() => opens.replace(Option.some(container), next)),
                    );
                });
                const changes = Record.collect(seen, (at, control): readonly Change[] =>
                    Option.match(Record.get(carried, at), {
                        onNone: () => [Change.Appeared({ at })],
                        onSome: (before) => {
                            const from = Option.map(before.label, Struct.get('text'));
                            const to = Option.map(control.label, Struct.get('text'));
                            return [
                                ...(Option.isSome(before.retired) ? [Change.Appeared({ at })] : []),
                                ...(Equal.equals(from, to) ? [] : [Change.Relabeled({ at, from, to })]),
                                ...(isSameShape(before, control) && !Option.exists(control.options, (listed) => Array.isArray(listed) && !Option.contains(before.options, listed)) ? [] : [Change.Changed({ at })]),
                            ];
                        },
                    }),
                );
                return [[...(Option.isNone(held) ? [Change.Appeared({ at: container })] : []), ...changes.flat(), ...Record.keys(retiring).map((at) => Change.Retired({ at }))], new InterfaceMap({ application, containers: Option.getOrElse(linked, () => next) })];
            },
        });
    }

    learn(described: InterfaceDescription): readonly [InterfaceDescription, InterfaceMap] {
        const { builds } = this.application;
        const build = Array.head(builds);
        const held = Option.flatMap(build, (at) => Record.get(this.application.options, at)).pipe(Option.getOrElse(Array.empty), HashMap.fromIterable);
        const seen = described.containers
            .flatMap(Struct.get('controls'))
            .flatMap(({ value, options = [] }) => (value?._tag === 'text' ? options.filter(({ label }) => label === value.value) : []))
            .map(({ locator, ...stated }) => [locator, stated] as const);
        const learned = HashMap.setMany(held, seen);
        return [
            InterfaceDescription.make(describedOptions.modifyAll(Array.map(Array.map((option) => ({ ...option, ...learned.pipe(HashMap.get(option.locator), Option.getOrUndefined) }))))(described)),
            build.pipe(
                Option.filter(() => seen.some(([locator, stated]) => !held.pipe(HashMap.get(locator), Option.contains(stated)))),
                Option.match({
                    onNone: () => this,
                    onSome: (at) => new InterfaceMap({ containers: this.containers, application: { ...this.application, options: { ...Record.filter(this.application.options, (_, under) => builds.includes(under)), [at]: Array.fromIterable(learned) } } }),
                }),
            ),
        ];
    }

    prove({ at, from, outcome }: { readonly at: typeof Element.Opener.Type; readonly from: typeof Action.Route.Kind.Type; readonly outcome: (typeof Action.Outcome.Type)['outcomes'][number] }): InterfaceMap {
        const build = Array.head(this.application.builds);
        const path = Optic.id<InterfaceMap['containers']>().at(at.container).key('controls').at(at.control).key('route');
        return Option.match(
            Option.all({
                attempt: Result.match(outcome, {
                    onSuccess: ({ proof, route, tried }) => Option.map(Option.liftPredicate(proof, isProven), () => ({ passed: Option.some<typeof Action.Route.Kind.Type>(route?._tag ?? 'accessibility'), failed: tried.map(Struct.get('route')) })),
                    onFailure: () => Option.some({ passed: Option.none<typeof Action.Route.Kind.Type>(), failed: Array.drop(Action.Route.Kind.literals, Action.Route.Kind.literals.indexOf(from)) }),
                }),
                held: Option.getSuccess(path.getResult(this.containers)),
            }),
            {
                onNone: () => this,
                onSome: ({ attempt: { passed, failed }, held }) => {
                    const prior = held.pipe(
                        Option.filter((route) => Equal.equals(route.build, build)),
                        Option.match({ onNone: Array.empty, onSome: Struct.get('failed') }),
                    );
                    return new InterfaceMap({ application: this.application, containers: path.replace(Option.some({ build, passed, failed: Array.difference(Array.union(prior, failed), Option.toArray(passed)) }), this.containers) });
                },
            },
        );
    }

    observePointer(pointer: (typeof Element.InterfaceTree.Type)['pointer']): InterfaceMap {
        const { builds, cursors } = this.application;
        return Option.match(
            Option.all({
                build: Array.head(builds),
                tool: Option.fromUndefinedOr(pointer?.tool),
                cursor: Option.filterMap(Option.fromUndefinedOr(pointer?.cursor), Filter.tagged('custom')),
            }),
            {
                onNone: () => this,
                onSome: ({ build, tool, cursor: { digest } }) =>
                    new InterfaceMap({
                        containers: this.containers,
                        application: {
                            ...this.application,
                            cursors: Record.makeReducerUnion(Record.makeReducerUnion(Record.makeReducerUnion(Number.ReducerSum))).combine(
                                Record.filter(cursors, (_, at) => builds.includes(at)),
                                { [build]: { [digest]: { [tool]: 1 } } },
                            ),
                        },
                    }),
            },
        );
    }

    // --- [STORAGE]

    static readonly Entry = Entry;
    static readonly Coverage = Coverage;
    static readonly catalog = Catalog.make({ tables: [applications, containers] });
    static readonly Store = Context.Service<
        InterfaceMap,
        {
            readonly use: <A, E>(instance: Watched, use: (opened: Effect.Success<ReturnType<typeof InterfaceMap.open>>) => Effect.Effect<A, E>) => Effect.Effect<A, E | Effect.Error<ReturnType<typeof InterfaceMap.open>>>;
            readonly read: (bundle: string) => Effect.Effect<Readonly<Record<string, InterfaceMap>>, Effect.Error<ReturnType<typeof InterfaceMap.open>>>;
        }
    >('@rasm/macos-automation/interface/map.node/Store');
    static readonly read = Effect.fn('InterfaceMap.read')(function* (bundle: string, language: string) {
        const [held, entries] = yield* Effect.annotateLogs(Effect.all([Table.get(applications, { bundle, language }), Table.select(containers, { bundle: [bundle], language: [language] })]), { bundle, language });
        return new InterfaceMap({
            application: Option.match(held, { onNone: () => InterfaceMap.empty.application, onSome: Struct.get('body') }),
            containers: Record.fromIterableWith(entries, ({ locator, body }) => [locator, body]),
        });
    });
    static readonly open = Effect.fn('InterfaceMap.open')(function* (bundle: string, language: string) {
        const [loaded, user, sql, services] = yield* Effect.all([InterfaceMap.read(bundle, language), Effect.sync(() => userInfo()), SqlClient.SqlClient, Effect.context<Storage>()]);
        const state = yield* SynchronizedRef.make(loaded);
        const isSameEntry = Schema.toEquivalence(Entry);
        const change = <A>(step: (map: InterfaceMap) => readonly [A, InterfaceMap]) =>
            SynchronizedRef.modifyEffect(state, (map) => {
                const [value, next] = step(map);
                const rows = Array.filterMap(Record.toEntries(next.containers), ([locator, body]) => (Option.exists(Record.get(map.containers, locator), (held) => isSameEntry(held, body)) ? Result.failVoid : Result.succeed({ bundle, language, locator, body })));
                const writes = [...(next.application === map.application ? [] : [Table.upsert(applications, [{ bundle, language, body: next.application }])]), ...Array.match(rows, { onEmpty: () => [], onNonEmpty: (changed) => [Table.upsert(containers, changed)] })];
                return (Array.isReadonlyArrayNonEmpty(writes) ? sql.withTransaction(Effect.all(writes)) : Effect.void).pipe(Effect.as([value, next] as const), Effect.provideContext(services));
            });
        return {
            present: SynchronizedRef.get(state),
            observe: Effect.fn('InterfaceMap.observe')(function* (read: typeof Element.Observation.Type) {
                const changes = yield* change((map) => map.observe(read, user));
                if (Array.isReadonlyArrayNonEmpty(changes)) {
                    yield* Effect.logDebug('interface map changed').pipe(
                        Effect.annotateLogs({
                            bundle,
                            language,
                            container: read.container,
                            kind: read.kind,
                            new: changes.some(({ at }) => at === read.container),
                            ...Record.map(
                                Array.groupBy(changes, ({ _tag }): string => _tag),
                                Array.length,
                            ),
                        }),
                    );
                }
            }),
            learn: (described: InterfaceDescription) => change((map) => map.learn(described)),
            prove: (proofs: readonly Parameters<InterfaceMap['prove']>[0][]) => change((map) => [undefined, proofs.reduce((proven, proof) => proven.prove(proof), map)] as const),
            observePointer: (pointer: (typeof Element.InterfaceTree.Type)['pointer']) => change((map) => [undefined, map.observePointer(pointer)] as const),
        };
    });
    static readonly layer = (folder: string) => Layer.effect(InterfaceMap.Store, makeStore).pipe(Layer.provide(Catalog.layer(InterfaceMap.catalog, SqliteNode.layer({ filename: join(folder, 'map.sqlite') }))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const describedOptions = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls').forEach((control) => control.optionalKey('options').notUndefined()));
const makeStore = Effect.gen(function* () {
    const [server, scope, stored] = yield* Effect.all([AutomationClient, Effect.scope, Effect.context<Storage>()]);
    const maps = yield* RcMap.make({ lookup: ({ identifier, language }: Pick<Watched, 'identifier' | 'language'>) => InterfaceMap.open(identifier, language) });
    const driven: RcMap.RcMap<Watched, Effect.Success<ReturnType<typeof InterfaceMap.open>>, Effect.Error<ReturnType<typeof InterfaceMap.open>>> = yield* RcMap.make({
        lookup: ({ instance, ...application }: Watched) => {
            const exited = SubscriptionRef.changes(server.running).pipe(Stream.dropWhile(Predicate.not(Function.flow(Instance.byInstance, Record.has(instance)))), Stream.filter(Predicate.not(Function.flow(Instance.running, Record.has(instance)))), Stream.runHead);
            return RcMap.get(maps, application).pipe(Effect.tap(exited.pipe(Effect.andThen(RcMap.invalidate(driven, { instance, ...application })), Effect.forkIn(scope))));
        },
        idleTimeToLive: Duration.infinity,
    });
    const use = <A, E>({ instance, identifier, language }: Watched, step: (opened: Effect.Success<ReturnType<typeof InterfaceMap.open>>) => Effect.Effect<A, E>) =>
        RcMap.get(driven, { instance, identifier, language }).pipe(Effect.tapError(Function.constant(RcMap.invalidate(driven, { instance, identifier, language }))), Effect.flatMap(step), Effect.scoped);
    yield* server.observations.pipe(
        Stream.filterMap(({ instance, identifier, language, observation }) => (identifier === undefined ? Result.failVoid : Result.succeed({ watched: { instance, identifier, language }, observation }))),
        Stream.mapEffect(({ watched, observation }) => use(watched, ({ observe }) => observe(observation)).pipe(Effect.ignore({ log: 'Warn', message: 'interface map observation failed' }), Effect.annotateLogs(watched))),
        Stream.runDrain,
        Effect.tapCause((cause) => Effect.logError('interface map observations ended', cause)),
        Effect.forkScoped,
    );
    return {
        use,
        read: (bundle: string) =>
            Table.select(applications, { bundle: [bundle] }).pipe(
                Effect.flatMap((rows) => Effect.all(Record.fromIterableWith(rows, ({ language }) => [language, RcMap.getOption(maps, { identifier: bundle, language }).pipe(Effect.flatMap(Option.match({ onNone: () => InterfaceMap.read(bundle, language), onSome: Struct.get('present') })))]))),
                Effect.scoped,
                Effect.provideContext(stored),
            ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceMap };
