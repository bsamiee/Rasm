import { type UserInfo, userInfo } from 'node:os';
import { basename, extname, join } from 'node:path';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/sqlite-node';
import { Table } from '@rasm/database/table';
import { Array, Context, Data, DateTime, Duration, Effect, Equal, Filter, Function, HashMap, HashSet, Layer, Optic, Option, Order, Predicate, RcMap, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, String, Struct, SubscriptionRef, SynchronizedRef } from 'effect';
import { SqlClient } from 'effect/sql';
import { Action } from '#/action';
import { Instance } from '#/application/instance';
import { AutomationClient } from '#/client';
import { Element } from '#/element';
import { InterfaceDescription } from '#/interface/description';

// --- [TYPES] ---------------------------------------------------------------------------

type Application = typeof applications.schema.fields.body.Type;
type Container = typeof containers.schema.fields.body.Type;
type Watched = Pick<typeof Instance.Watched.Type, 'instance' | 'identifier' | 'language'>;
type Change = Data.TaggedEnum<{
    Appeared: { readonly at: string };
    Changed: { readonly at: string };
    Relabeled: { readonly at: string; readonly from: Option.Option<string>; readonly to: Option.Option<string> };
    Retired: { readonly at: string };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const HISTORY = { builds: 8, openers: 4 } as const;
const RETIREMENT = { misses: 3, revisions: 2 } as const;
const STATIC = Struct.keys(Struct.omit(Element.ControlDescriptor.fields, ['label', 'options', 'opens']));
const ALIKE = ['parent', 'role', 'kind', 'help'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const PROVEN = Action.Outcome.fields.outcomes.value.success.fields.proof.pick(['accepted', 'change', 'value', 'scrollLimit']);
const Stats = Schema.Struct({
    seen: Schema.Natural,
    missed: Schema.Natural,
    first: Schema.DateTimeUtcFromString,
    last: Schema.DateTimeUtcFromString,
    revision: Schema.DateTimeUtcFromString,
    since: Schema.OptionFromOptionalKey(Schema.String),
    verified: Schema.OptionFromOptionalKey(Schema.String),
    persistent: Schema.Boolean,
    unexplained: Schema.Array(Schema.DateTimeUtcFromString),
});
const entry = <Atoms extends Schema.Top>(atoms: Atoms) =>
    Schema.Struct({
        container: Schema.Struct({
            ...Struct.pick(Element.Observation.fields, ['kind', 'title', 'modal', 'layer', 'size', 'default', 'cancel', 'close']),
            openers: Schema.Array(Schema.Struct({ ...Element.Opener.fields, stats: Stats })),
            stats: Stats,
            scopes: Schema.Array(Schema.Struct({ at: Schema.DateTimeUtcFromString, atoms })),
        }),
        controls: Schema.Record(
            Element.Locator,
            Schema.Struct({
                ...Struct.omit(Element.ControlDescriptor.fields, ['options']),
                options: Schema.OptionFromOptionalKey(Schema.Union([Schema.Array(Schema.String), Schema.Struct({ count: Schema.Natural })])),
                frame: Schema.OptionFromOptionalKey(Element.Frame),
                value: Schema.OptionFromOptionalKey(Element.Value),
                presence: Schema.OptionFromOptionalKey(Schema.Struct({ with: atoms, against: atoms })),
                stats: Stats,
                retired: Schema.OptionFromOptionalKey(Schema.String),
                route: Schema.OptionFromOptionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), passed: Schema.OptionFromOptionalKey(Action.Route.Kind), failed: Schema.Array(Action.Route.Kind) })),
            }),
        ),
    });
const Entry = Element.Condition.pipe(Schema.Array, entry);
const Interned = Schema.Struct({ conditions: Schema.Array(Element.Condition), ...Schema.Natural.pipe(Schema.Array, entry).fields }).pipe(
    Schema.decodeTo(Schema.toType(Entry), {
        decode: SchemaGetter.transformEffect((interned, options) => {
            const { conditions, container, controls } = interned;
            const atomAt = (at: number) => Array.get(conditions, at);
            const scopeAtoms = Option.getOrUndefined(Option.all(container.scopes.map(({ atoms }) => Option.all(atoms.map(atomAt)))));
            const resolvedControls = Option.getOrUndefined(
                Option.all(
                    Record.map(controls, (control) => {
                        const presence = Option.getOrUndefined(control.presence);
                        if (presence === undefined) {
                            return Option.some({ ...control, presence: Option.none() });
                        }
                        const seen = Option.getOrUndefined(Option.all(presence.with.map(atomAt)));
                        const against = Option.getOrUndefined(Option.all(presence.against.map(atomAt)));
                        return seen === undefined || against === undefined ? Option.none() : Option.some({ ...control, presence: Option.some({ with: seen, against }) });
                    }),
                ),
            );
            if (scopeAtoms === undefined || resolvedControls === undefined) {
                return Effect.fail(new SchemaIssue.InvalidValue({ message: `condition index out of bounds (length ${conditions.length})` }, interned, options));
            }
            return Effect.succeed({
                container: { ...container, scopes: Array.zipWith(container.scopes, scopeAtoms, (scope, atoms) => ({ ...scope, atoms })) },
                controls: resolvedControls,
            });
        }),
        encode: SchemaGetter.transform(({ container, controls }) => {
            const conditions = Array.dedupe([...container.scopes.flatMap(Struct.get('atoms')), ...Array.getSomes(Record.values(controls).map(Struct.get('presence'))).flatMap(({ with: seen, against }) => [...seen, ...against])]);
            const positions = HashMap.fromIterable(conditions.map((atom, at) => [atom, at] as const));
            const place = Array.flatMap((atom: typeof Element.Condition.Type) => positions.pipe(HashMap.get(atom), Option.toArray));
            return {
                conditions,
                container: { ...container, scopes: container.scopes.map((scope) => ({ ...scope, atoms: place(scope.atoms) })) },
                controls: Record.map(controls, (control) => ({ ...control, presence: Option.map(control.presence, Struct.evolve({ with: place, against: place })) })),
            };
        }),
    }),
);
const applications = Table.make(
    'applications',
    {
        bundle: Schema.String,
        language: Schema.String,
        body: Schema.fromJsonString(
            Schema.Struct({
                builds: Schema.Array(Schema.String),
                options: Schema.Record(Schema.String, Schema.Array(Schema.Tuple([InterfaceDescription.Locator, Element.cases.option.mapFields(Struct.omit(['_tag', 'ref', 'children']))]))).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
                cursors: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Natural))).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            }),
        ),
    },
    { key: ['bundle', 'language'], documents: { body: [] } },
);
const containers = Table.make('containers', { ...Struct.pick(applications.schema.fields, ['bundle', 'language']), locator: Element.Locator, body: Schema.fromJsonString(Interned) }, { key: ['bundle', 'language', 'locator'], documents: { body: [Schema.fromJsonString(Entry)] } });
const catalog = Catalog.make({ tables: [applications, containers] });
const Change = Data.taggedEnum<Change>();

class InterfaceMap extends Data.Class<{ readonly application: Application; readonly containers: Readonly<Record<string, Container>> }> {
    // --- [LOOKUPS]

    static readonly #known = Function.memoize(({ application, containers: held }: InterfaceMap) => {
        const build = Array.head(application.builds);
        const current = Record.filter(held, ({ container }) => Equal.equals(container.stats.verified, build));
        const labels = Record.values(current)
            .filter(({ container }) => container.kind === 'menu')
            .flatMap(({ controls }) => Record.values(controls))
            .filter(({ retired }) => Option.isNone(retired))
            .flatMap(({ label }) => Option.toArray(label))
            .filter(({ source }) => source !== 'recognized')
            .map(({ text }) => text);
        return Record.isEmptyRecord(held) ? Option.none() : Option.some({ build, containers: Record.keys(current), labels: Array.dedupe(labels) });
    });
    static readonly #coverage = Function.memoize(({ application, containers: held }: InterfaceMap) => {
        const build = Array.head(application.builds);
        const current = Record.toEntries(held).filter(([, value]) => Equal.equals(build, value.container.stats.verified));
        const openers = current
            .flatMap(([container, { controls }]) => Record.toEntries(controls).map(([control, stored]) => ({ container, control, stored })))
            .filter(({ stored: { retired, opens, label, kind, options } }) => {
                if (Option.isSome(retired)) {
                    return false;
                }
                if (kind === 'choice' && Option.isNone(options)) {
                    return true;
                }
                const target = Option.getOrUndefined(opens);
                if (target !== undefined) {
                    return !Record.has(held, target);
                }
                const text = Option.getOrUndefined(label)?.text;
                return text !== undefined && (text.endsWith('…') || text.endsWith('...'));
            })
            .map(({ container, control }) => ({ container, control }));
        return {
            build,
            containers: HashMap.fromIterable(
                Map.groupBy(current, ([, { container }]) => container.kind)
                    .entries()
                    .map(([kind, grouped]) => [kind, grouped.length] as const),
            ),
            earlier: Record.size(held) - current.length,
            openers,
        };
    });
    static readonly #byOpener = Function.memoize(({ containers: held }: InterfaceMap) =>
        Record.fromEntries(
            Record.toEntries(held)
                .filter(([, { container }]) => container.kind === 'menu')
                .flatMap(([locator, { container }]) => container.openers.map(({ control }) => [control, locator] as const)),
        ),
    );

    get known() {
        return InterfaceMap.#known(this);
    }

    get coverage() {
        return InterfaceMap.#coverage(this);
    }

    menu(opener: string) {
        const locator = Option.getOrUndefined(Record.get(InterfaceMap.#byOpener(this), opener));
        if (locator === undefined) {
            return Option.none();
        }
        return Record.get(this.containers, locator).pipe(
            Option.filter((stored) => Equal.equals(Array.head(this.application.builds), stored.container.stats.verified)),
            Option.map((stored) => ({ locator, entry: stored })),
        );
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
        const { build, container, opened } = read;
        const { hide, hideValue } = buildRedactor(read.documents, user);
        const scope: (typeof Element.Observation.Type)['conditions'] = read.conditions.map(Element.Condition.matchOrElse({ value: (atom) => ({ ...atom, value: hideValue(atom.value) }) }, Function.identity));
        const shapes = Record.map(read.controls, (shape, locator) => ({
            ...Struct.evolve(shape, { label: Option.map(Struct.evolve({ text: hide })), help: Option.map(hide), options: Option.map(Array.map(hide)) }),
            frame: Record.get(read.layout, locator),
            value: Option.map(Record.get(read.values, locator), hideValue),
        }));
        const builds = Array.take(Array.dedupe([...Option.toArray(build), ...this.application.builds]), HISTORY.builds);
        const application = Equal.equals(builds, this.application.builds) ? this.application : { ...this.application, builds };
        const held = Record.get(this.containers, container);
        const { controls: stored, container: last } = Option.getOrElse(held, (): Pick<Container, 'controls'> & { readonly container: Pick<Container['container'], 'openers' | 'scopes'> } => ({ controls: {}, container: { openers: [], scopes: [] } }));
        const cause: typeof read.opener = Option.exists(held, (prior) => !DateTime.isGreaterThan(opened, prior.container.stats.revision)) ? Option.none() : read.opener;
        const record = recordStats(read);
        const paired = matchMovedControls(shapes, stored, build);
        const seen = reconcileSeen(shapes, stored, paired, scope, build, record);
        const missed = reconcileAbsent(shapes, { controls: stored, scopes: last.scopes }, new Set(Record.values(paired)), application.builds, { ...read, scope });
        const observed = { ...seen, ...missed };
        const controls = Record.filterMap(observed, ({ control, changes }) => (Option.isNone(build) && changes.some(Change.$is('Retired')) ? Result.failVoid : Result.succeed(control)));
        const pending = HashSet.fromIterable(
            Record.values(controls)
                .filter((control) => Option.isNone(control.presence) && Option.isNone(control.retired))
                .map((control) => control.stats.last),
        );
        const lead = Option.map(cause, (by) => ({
            ...by,
            stats: Array.findFirst(last.openers, (prior) => prior.container === by.container && prior.control === by.control).pipe(Option.map(Struct.get('stats')), record),
        }));
        const kept: Container = {
            container: {
                ...Struct.pick(read, ['kind', 'modal', 'layer', 'size', 'default', 'cancel', 'close']),
                title: Option.map(read.title, hide),
                openers: Array.take(
                    Array.dedupeWith([...Option.toArray(lead), ...last.openers], (left, right) => left.container === right.container && left.control === right.control),
                    HISTORY.openers,
                ),
                stats: Option.map(held, (prior) => prior.container.stats).pipe(record),
                scopes: [{ at: read.at, atoms: scope }, ...last.scopes].filter((reading) => HashSet.has(pending, reading.at)),
            },
            controls,
        };
        const next = Record.set(this.containers, container, kept);
        const linked = Option.gen(function* () {
            const by = yield* Option.filter(cause, (leading) => leading.container !== container);
            const from = yield* Record.get(next, by.container);
            const opener = yield* Option.filter(Record.get(from.controls, by.control), ({ opens }) => !Option.contains(opens, container));
            return Record.set(next, by.container, { ...from, controls: Record.set(from.controls, by.control, { ...opener, opens: Option.some(container) }) });
        });
        return [[...(Option.isNone(held) ? [Change.Appeared({ at: container })] : []), ...Record.values(observed).flatMap(({ changes }): readonly Change[] => changes)], new InterfaceMap({ application, containers: Option.getOrElse(linked, () => next) })];
    }

    learn(described: InterfaceDescription): readonly [InterfaceDescription, InterfaceMap] {
        const { builds, options: stored } = this.application;
        const build = Array.head(builds);
        const held = Option.flatMap(build, (at) => Record.get(stored, at)).pipe(Option.getOrElse(Array.empty), HashMap.fromIterable);
        const seen = described.containers
            .flatMap(Struct.get('controls'))
            .flatMap(({ value, options = [] }) => (value?._tag === 'text' ? options.filter(({ label }) => label === value.value) : []))
            .map(({ locator, ...stated }) => [locator, stated] as const);
        const learned = HashMap.union(held, HashMap.fromIterable(seen));
        const fresh = seen.some(([locator, stated]) => !held.pipe(HashMap.get(locator), Option.contains(stated)));
        const taught = fresh ? Option.map(build, (at) => new InterfaceMap({ containers: this.containers, application: { ...this.application, options: { ...Record.filter(stored, (_, under) => builds.includes(under)), [at]: Array.fromIterable(learned) } } })) : Option.none();
        const enrich = controlOptions.modifyAll((option) => ({ ...option, ...learned.pipe(HashMap.get(option.locator), Option.getOrUndefined) }));
        return [InterfaceDescription.make(describedControls.modifyAll(Array.map(enrich))(described)), Option.getOrElse(taught, () => this)];
    }

    prove({ at, from, outcome }: { readonly at: typeof Element.Opener.Type; readonly from: typeof Action.Route.Kind.Type; readonly outcome: (typeof Action.Outcome.Type)['outcomes'][number] }): InterfaceMap {
        const build = Array.head(this.application.builds);
        const attempt = Result.match(outcome, {
            onSuccess: ({ proof, route, tried }) => (Schema.is(PROVEN)(proof) ? Option.some({ passed: Option.some<typeof Action.Route.Kind.Type>(route?._tag ?? 'accessibility'), failed: tried.map(Struct.get('route')) }) : Option.none()),
            onFailure: () => Option.some({ passed: Option.none<typeof Action.Route.Kind.Type>(), failed: Array.drop(Action.Route.Kind.literals, Action.Route.Kind.literals.indexOf(from)) }),
        });
        const proven = Option.gen(this, function* () {
            const { passed, failed } = yield* attempt;
            const stored = yield* Record.get(this.containers, at.container);
            const control = yield* Record.get(stored.controls, at.control);
            const prior = Option.filter(control.route, (held) => Equal.equals(held.build, build));
            const route = { build, passed, failed: Array.difference(Array.union(Option.match(prior, { onNone: Array.empty, onSome: Struct.get('failed') }), failed), Option.toArray(passed)) };
            return new InterfaceMap({ application: this.application, containers: Record.set(this.containers, at.container, { ...stored, controls: Record.set(stored.controls, at.control, { ...control, route: Option.some(route) }) }) });
        });
        return Option.getOrElse(proven, () => this);
    }

    observePointer(pointer: (typeof Element.InterfaceTree.Type)['pointer']): InterfaceMap {
        const seen = Option.getOrUndefined(
            Option.all({
                build: Array.head(this.application.builds),
                tool: Option.fromUndefinedOr(pointer?.tool),
                digest: Option.fromUndefinedOr(pointer?.cursor).pipe(Option.filterMap(Filter.tagged<NonNullable<(typeof Element.Pointer.Type)['cursor']>>()('custom')), Option.map(Struct.get('digest'))),
            }),
        );
        if (seen === undefined) {
            return this;
        }
        const { build, tool, digest } = seen;
        const { builds, cursors } = this.application;
        const held = Option.getOrElse(Record.get(cursors, build), Record.empty<string, Readonly<Record<string, number>>>);
        const tools = Option.getOrElse(Record.get(held, digest), Record.empty<string, number>);
        const counted = { ...held, [digest]: { ...tools, [tool]: Option.getOrElse(Record.get(tools, tool), () => 0) + 1 } };
        return new InterfaceMap({ containers: this.containers, application: { ...this.application, cursors: { ...Record.filter(cursors, (_, at) => builds.includes(at)), [build]: counted } } });
    }

    // --- [STORAGE]

    static readonly catalog = catalog;
    static readonly Store = Context.Service<
        InterfaceMap,
        {
            readonly use: <A, E>(instance: Watched, use: (opened: Effect.Success<ReturnType<typeof InterfaceMap.open>>) => Effect.Effect<A, E>) => Effect.Effect<A, E | Effect.Error<ReturnType<typeof InterfaceMap.open>>>;
            readonly read: (bundle: string) => Effect.Effect<Readonly<Record<string, InterfaceMap>>, Effect.Error<ReturnType<typeof InterfaceMap.open>>>;
        }
    >('@rasm/macos-automation/interface/map/Store');
    static readonly read = Effect.fn('InterfaceMap.read')(function* (bundle: string, language: string) {
        const [held, entries] = yield* Effect.annotateLogs(Effect.all([Table.get(applications, { bundle, language }), Table.select(containers, { bundle: [bundle], language: [language] })]), { bundle, language });
        return new InterfaceMap({
            application: Option.match(held, { onNone: () => InterfaceMap.empty.application, onSome: Struct.get('body') }),
            containers: Record.fromIterableWith(entries, ({ locator, body }) => [locator, body]),
        });
    });
    static readonly open = Effect.fn('InterfaceMap.open')(function* (bundle: string, language: string) {
        const [loaded, user, sql, services] = yield* Effect.all([InterfaceMap.read(bundle, language), Effect.sync(() => userInfo()), SqlClient.SqlClient, Effect.context<Effect.Services<ReturnType<typeof InterfaceMap.read> | ReturnType<typeof Table.upsert>>>()]);
        const state = yield* SynchronizedRef.make(loaded);
        const session = new Session(bundle, language, user, state, sql, services);
        return {
            present: session.present,
            observe: (read: typeof Element.Observation.Type) => session.observe(read),
            learn: (described: InterfaceDescription) => session.learn(described),
            prove: (proofs: readonly Parameters<InterfaceMap['prove']>[0][]) => session.prove(proofs),
            observePointer: (pointer: (typeof Element.InterfaceTree.Type)['pointer']) => session.observePointer(pointer),
        };
    });
    static readonly layer = (folder: string) => Layer.effect(InterfaceMap.Store, makeStore).pipe(Layer.provide(Catalog.layer(InterfaceMap.catalog, SqliteNode.layer({ filename: join(folder, 'map.sqlite') }))));
}

// --- [SERVICES] ------------------------------------------------------------------------

class Session {
    readonly #bundle: string;
    readonly #language: string;
    readonly #user: UserInfo<string>;
    readonly #state: SynchronizedRef.SynchronizedRef<InterfaceMap>;
    readonly #sql: SqlClient.SqlClient;
    readonly #services: Context.Context<Effect.Services<ReturnType<typeof InterfaceMap.read> | ReturnType<typeof Table.upsert>>>;
    readonly present: Effect.Effect<InterfaceMap>;

    constructor(bundle: string, language: string, user: UserInfo<string>, state: SynchronizedRef.SynchronizedRef<InterfaceMap>, sql: SqlClient.SqlClient, services: Context.Context<Effect.Services<ReturnType<typeof InterfaceMap.read> | ReturnType<typeof Table.upsert>>>) {
        this.#bundle = bundle;
        this.#language = language;
        this.#user = user;
        this.#state = state;
        this.#sql = sql;
        this.#services = services;
        this.present = SynchronizedRef.get(state);
    }

    #change<A>(step: (map: InterfaceMap) => readonly [A, InterfaceMap]) {
        return SynchronizedRef.modifyEffect(this.#state, (map) => {
            const [value, next] = step(map);
            const rows = Array.filterMap(Record.toEntries(next.containers), ([locator, body]) => (body === map.containers[locator] ? Result.failVoid : Result.succeed({ bundle: this.#bundle, language: this.#language, locator, body })));
            const writes = [...(next.application === map.application ? [] : [Table.upsert(applications, [{ bundle: this.#bundle, language: this.#language, body: next.application }])]), ...(Array.isReadonlyArrayNonEmpty(rows) ? [Table.upsert(containers, rows)] : [])];
            return this.#sql.withTransaction(Effect.all(writes)).pipe(Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(writes))), Effect.as([value, next] as const), Effect.provideContext(this.#services));
        });
    }

    observe(read: typeof Element.Observation.Type) {
        return Effect.gen({ self: this }, function* () {
            const changes = yield* this.#change((map) => map.observe(read, this.#user));
            if (Array.isReadonlyArrayEmpty(changes)) {
                return;
            }
            const counts = Record.fromEntries(
                Map.groupBy(changes, Struct.get('_tag'))
                    .entries()
                    .map(([tag, group]) => [tag, group.length]),
            );
            yield* Effect.annotateLogs(Effect.logDebug('interface map changed'), {
                bundle: this.#bundle,
                language: this.#language,
                container: read.container,
                kind: read.kind,
                new: changes.some(({ at }) => at === read.container),
                ...counts,
            });
        }).pipe(Effect.withSpan('InterfaceMap.observe'));
    }

    learn(described: InterfaceDescription) {
        return this.#change((map) => map.learn(described));
    }

    prove(proofs: readonly Parameters<InterfaceMap['prove']>[0][]) {
        return this.#change((map) => [undefined, proofs.reduce((proven, proof) => proven.prove(proof), map)] as const);
    }

    observePointer(pointer: (typeof Element.InterfaceTree.Type)['pointer']) {
        return this.#change((map) => [undefined, map.observePointer(pointer)] as const);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildRedactor = (documents: readonly string[], { username, homedir }: Pick<UserInfo<string>, 'username' | 'homedir'>) => {
    const texts = Array.sort(Array.dedupe([...documents.flatMap((path) => [path, basename(path), basename(path, extname(path))]), homedir, username].filter(String.isNonEmpty)), Order.mapInput(Order.flip(Order.Number), String.length));
    const pattern = Array.isReadonlyArrayNonEmpty(texts) ? new RegExp(`(?<![\\p{L}\\p{M}\\p{N}])(?:${texts.map(RegExp.escape).join('|')})(?![\\p{L}\\p{M}\\p{N}])`, 'gu') : undefined;
    const hide = pattern === undefined ? Function.identity<string> : (text: string) => text.replaceAll(pattern, (found) => (found === homedir ? '~' : '<private>'));
    return { hide, hideValue: (value: typeof Element.Value.Type) => (Predicate.isString(value) ? hide(value) : value) };
};
const recordStats =
    ({ at, opened, build }: Pick<typeof Element.Observation.Type, 'at' | 'opened' | 'build'>) =>
    (stats: Option.Option<Container['container']['stats']>) =>
        Option.match(stats, {
            onNone: () => ({ seen: 1, missed: 0, first: at, last: at, revision: opened, since: build, verified: build, persistent: false, unexplained: [] }),
            onSome: (prior) => ({ ...prior, seen: prior.seen + (DateTime.isGreaterThan(opened, prior.revision) ? 1 : 0), last: at, revision: DateTime.max(prior.revision, opened), verified: build }),
        });
const matchMovedControls = (shapes: Record.ReadonlyRecord<string, typeof Element.ControlDescriptor.Type & { readonly frame: Option.Option<typeof Element.Frame.Type>; readonly value: Option.Option<typeof Element.Value.Type> }>, stored: Container['controls'], build: Option.Option<string>) => {
    const [, pairs] = Array.mapAccum(
        Record.toEntries(shapes).filter(([locator, shape]) => shape.positional && !Record.has(stored, locator)),
        Record.toEntries(stored).filter(([locator, control]) => !Record.has(shapes, locator) && control.positional && Option.isNone(control.retired) && !Equal.equals(control.stats.verified, build)),
        (left, [locator, shape]) => {
            const to = Option.getOrUndefined(shape.frame);
            const matched =
                to === undefined
                    ? undefined
                    : Option.getOrUndefined(
                          Array.findFirst(left, ([, control]) => {
                              const from = Option.getOrUndefined(control.frame);
                              return from !== undefined && Equal.equals(Struct.pick(control, ALIKE), Struct.pick(shape, ALIKE)) && Math.max(Math.abs(from[0][0] - to[0][0]), Math.abs(from[0][1] - to[0][1])) <= 8;
                          }),
                      );
            return matched === undefined ? ([left, Option.none()] as const) : ([left.filter(([at]) => at !== matched[0]), Option.some([locator, matched[0]] as const)] as const);
        },
    );
    return Record.fromEntries(Array.getSomes(pairs));
};
const reconcileSeen = (
    shapes: Record.ReadonlyRecord<string, typeof Element.ControlDescriptor.Type & { readonly frame: Option.Option<typeof Element.Frame.Type>; readonly value: Option.Option<typeof Element.Value.Type> }>,
    stored: Container['controls'],
    paired: Record.ReadonlyRecord<string, string>,
    scope: (typeof Element.Observation.Type)['conditions'],
    build: Option.Option<string>,
    record: ReturnType<typeof recordStats>,
) =>
    Record.map(shapes, (shape, locator) => {
        const before = Option.getOrUndefined(Record.get(stored, paired[locator] ?? locator));
        const verified = before !== undefined && Equal.equals(before.stats.verified, build);
        const priorOptions = before === undefined ? undefined : Option.getOrUndefined(before.options);
        const options = Option.map(shape.options, (listed) => (priorOptions !== undefined && !Equal.equals(priorOptions, listed) && (!Array.isArray(priorOptions) || verified) ? { count: listed.length } : listed));
        const priorPresence = before === undefined ? undefined : Option.getOrUndefined(before.presence);
        const fromLabel = before === undefined ? Option.none() : Option.map(before.label, Struct.get('text'));
        const toLabel = Option.map(shape.label, Struct.get('text'));
        const changes: readonly Change[] =
            before === undefined
                ? [Change.Appeared({ at: locator })]
                : [
                      ...(Option.isSome(before.retired) ? [Change.Appeared({ at: locator })] : []),
                      ...(Equal.equals(fromLabel, toLabel) ? [] : [Change.Relabeled({ at: locator, from: fromLabel, to: toLabel })]),
                      ...(Equal.equals(Struct.pick(before, STATIC), Struct.pick(shape, STATIC)) && (Equal.equals(before.options, options) || !Option.exists(options, Array.isArray)) ? [] : [Change.Changed({ at: locator })]),
                  ];
        return {
            control: {
                ...shape,
                options,
                opens: Option.orElse(shape.opens, () => before?.opens ?? Option.none()),
                presence: priorPresence === undefined ? Option.none() : Option.some({ ...priorPresence, with: Array.union(priorPresence.with, scope) }),
                stats: { ...record(before === undefined ? Option.none() : Option.some(before.stats)), persistent: before !== undefined && (before.stats.persistent || Option.isSome(before.retired)) },
                retired: Option.none(),
                route: before?.route ?? Option.none(),
            },
            changes,
        };
    });
const conditionSubject = Element.Condition.matchOrElse({ value: ({ _tag, at }) => ({ _tag, at }) }, ({ _tag }) => ({ _tag }));
const reconcileAbsent = (
    shapes: Record.ReadonlyRecord<string, unknown>,
    { controls: stored, scopes }: { readonly controls: Container['controls']; readonly scopes: Container['container']['scopes'] },
    moved: ReadonlySet<string>,
    builds: readonly string[],
    { build, opened, truncated, scope }: Pick<typeof Element.Observation.Type, 'build' | 'opened' | 'truncated'> & { readonly scope: (typeof Element.Observation.Type)['conditions'] },
) => {
    const recent = Array.take(builds, 2);
    const absent = Record.filter(stored, (control, locator) => !Record.has(shapes, locator) && !moved.has(locator) && !Option.exists(control.retired, (under) => !recent.includes(under)));
    const scopesAt = Array.reduce(scopes, HashMap.empty<typeof opened, readonly (typeof Element.Condition.Type)[]>(), (acc, { at, atoms }) => HashMap.set(acc, at, [...acc.pipe(HashMap.get(at), Option.getOrElse(Array.empty)), ...atoms]));
    return Record.map(absent, (control, locator) => {
        if (Option.isSome(control.retired) || truncated) {
            return { control, changes: [] };
        }
        const seeded = Option.getOrUndefined(control.presence) ?? { with: scopesAt.pipe(HashMap.get(control.stats.last), Option.getOrElse(Array.empty)), against: [] };
        const explained = Array.isReadonlyArrayNonEmpty(Array.intersection(Array.difference(scope, seeded.with).map(conditionSubject), seeded.with.map(conditionSubject)));
        const unexplained = explained ? control.stats.unexplained : Array.take(Array.prepend(control.stats.unexplained, opened), RETIREMENT.misses);
        const retiring = !explained && (!Equal.equals(control.stats.verified, build) || (!control.stats.persistent && unexplained.length >= RETIREMENT.misses && Array.dedupe(unexplained).length >= RETIREMENT.revisions));
        return {
            control: { ...control, presence: Option.some(explained ? { ...seeded, against: Array.union(seeded.against, scope) } : seeded), stats: { ...control.stats, missed: control.stats.missed + 1, unexplained }, retired: retiring ? build : Option.none() },
            changes: retiring ? [Change.Retired({ at: locator })] : [],
        };
    });
};
const describedControls = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls'));
const controlOptions = Optic.id<InterfaceDescription['containers'][number]['controls'][number]>().optionalKey('options').notUndefined();
const makeStore = Effect.gen(function* () {
    const [server, scope, stored] = yield* Effect.all([AutomationClient, Effect.scope, Effect.context<Effect.Services<ReturnType<typeof InterfaceMap.read> | ReturnType<typeof Table.upsert>>>()]);
    const maps = yield* RcMap.make({ lookup: ({ identifier, language }: Pick<Watched, 'identifier' | 'language'>) => InterfaceMap.open(identifier, language) });
    const driven: RcMap.RcMap<Watched, Effect.Success<ReturnType<typeof InterfaceMap.open>>, Effect.Error<ReturnType<typeof InterfaceMap.open>>> = yield* RcMap.make({
        lookup: ({ instance, ...application }: Watched) => {
            const exited = SubscriptionRef.changes(server.running).pipe(Stream.dropWhile(Predicate.not(Function.flow(Instance.byInstance, Record.has(instance)))), Stream.filter(Predicate.not(Function.flow(Instance.running, Record.has(instance)))), Stream.runHead);
            return RcMap.get(maps, application).pipe(Effect.tap(exited.pipe(Effect.andThen(RcMap.invalidate(driven, { instance, ...application })), Effect.forkIn(scope))));
        },
        idleTimeToLive: Duration.infinity,
    });
    const acquire = ({ instance, identifier, language }: Watched) => RcMap.get(driven, { instance, identifier, language }).pipe(Effect.tapError(Function.constant(RcMap.invalidate(driven, { instance, identifier, language }))));
    const recordObservation = Effect.fnUntraced(
        function* ({ watched, observation }: { readonly watched: Watched; readonly observation: typeof Element.Observation.Type }) {
            const opened = yield* acquire(watched);
            yield* opened.observe(observation);
        },
        (effect, { watched }) => effect.pipe(Effect.scoped, Effect.ignore({ log: 'Warn', message: 'interface map observation failed' }), Effect.annotateLogs(watched)),
    );
    yield* server.observations.pipe(
        Stream.filterMap(({ instance, identifier, language, observation }) => (identifier === undefined ? Result.failVoid : Result.succeed({ watched: { instance, identifier, language }, observation }))),
        Stream.mapEffect(recordObservation),
        Stream.runDrain,
        Effect.tapCause((cause) => Effect.logError('interface map observations ended', cause)),
        Effect.forkScoped,
    );
    return {
        use: <A, E>(watched: Watched, use: (opened: Effect.Success<ReturnType<typeof InterfaceMap.open>>) => Effect.Effect<A, E>) => acquire(watched).pipe(Effect.flatMap(use), Effect.scoped),
        read: Effect.fnUntraced(
            function* (bundle: string) {
                const rows = yield* Table.select(applications, { bundle: [bundle] });
                const readLanguage = Effect.fnUntraced(function* ({ language }: { readonly language: string }) {
                    const opened = yield* RcMap.getOption(maps, { identifier: bundle, language });
                    const map = yield* Option.match(opened, { onNone: () => InterfaceMap.read(bundle, language), onSome: (held) => held.present });
                    return [language, map] as const;
                });
                return Record.fromEntries(yield* Effect.forEach(rows, readLanguage));
            },
            Effect.scoped,
            Effect.provideContext(stored),
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceMap };
