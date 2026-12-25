import { Array, Data, DateTime, Equal, Filter, Function, HashMap, Number, Optic, Option, Order, Predicate, Record, RegExp, Result, Schema, String, Struct } from 'effect';
import { Action } from '#/action';
import { InterfaceDescription } from '#/interface/description';
import { InterfaceElement } from '#/interface/element';
import { InterfaceSnapshot } from '#/interface/snapshot';
import type { InterfaceTree } from '#/interface/tree';

// --- [VALUES] --------------------------------------------------------------------------

const HISTORY = { builds: 8, openers: 4 } as const;
const RETIREMENT = { misses: 3, openings: 2, builds: 2 } as const;
const WORD_CHAR = /[\p{L}\p{M}\p{N}]/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Condition = InterfaceSnapshot.fields.conditions.value;
const Opener = InterfaceSnapshot.fields.opener.from.schema;
const StartingRoute = Action.RouteKind.pick(['accessibility', 'window']);
const StoredKind = InterfaceSnapshot.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt', 'menuBar', 'statusItem', 'menu']);
const Stats = Schema.Struct({
    seen: Schema.Natural,
    missed: Schema.Natural.pipe(Schema.overrideToEquivalence(() => Function.constTrue)),
    first: Schema.DateTimeUtcFromString,
    last: Schema.DateTimeUtcFromString.pipe(Schema.overrideToEquivalence(() => Function.constTrue)),
    lastOpened: Schema.DateTimeUtcFromString,
    firstBuild: Schema.OptionFromOptionalKey(Schema.String),
    lastBuild: Schema.OptionFromOptionalKey(Schema.String),
    persistent: Schema.Boolean,
    unexplained: Schema.Array(Schema.DateTimeUtcFromString),
});
const entryOf = <Conditions extends Schema.Top>(conditions: Conditions) =>
    Schema.Struct({
        container: Schema.Struct({
            kind: StoredKind,
            ...Struct.pick(InterfaceSnapshot.fields, ['title', 'modal', 'layer', 'size', 'default', 'cancel', 'close']),
            openers: Schema.Array(Schema.Struct({ ...Opener.fields, stats: Stats })),
            stats: Stats,
            readings: Schema.Array(Schema.Struct({ at: Stats.fields.last, conditions })),
        }),
        controls: Schema.Record(
            InterfaceElement.Locator,
            Schema.Struct({
                ...Struct.omit(InterfaceSnapshot.fields.controls.value.fields, ['options']),
                options: Schema.OptionFromOptionalKey(Schema.Union([Schema.Array(Schema.String), Schema.Struct({ count: Schema.Natural })])),
                frame: Schema.OptionFromOptionalKey(InterfaceElement.Frame),
                value: Schema.OptionFromOptionalKey(InterfaceElement.Scalar),
                presence: Schema.OptionFromOptionalKey(Schema.Struct({ present: conditions, absent: conditions })),
                stats: Stats,
                retired: Schema.OptionFromOptionalKey(Schema.String),
                route: Schema.OptionFromOptionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), passed: Schema.OptionFromOptionalKey(StartingRoute), failed: Schema.Array(Action.RouteKind) })),
            }),
        ),
    });
const Entry = Condition.pipe(Schema.Array, entryOf);
const Application = Schema.Struct({
    builds: Schema.Array(Schema.String),
    options: Schema.Record(Schema.String, Schema.Array(Schema.Tuple([InterfaceDescription.LocatorPath, InterfaceElement.cases.option.mapFields(Struct.omit(['_tag', 'ref', 'children']))]))),
    cursors: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Natural))),
});

type Stats = typeof Stats.Type;
type Entry = typeof Entry.Type;
type Control = Entry['controls'][string];
type Change = Data.TaggedEnum<{ Appeared: { readonly at: string }; Changed: { readonly at: string }; Relabeled: { readonly at: string; readonly from: Option.Option<string>; readonly to: Option.Option<string> }; Retired: { readonly at: string } }>;

const Change = Data.taggedEnum<Change>();

class InterfaceMap extends Data.Class<{ readonly application: typeof Application.Type; readonly containers: Readonly<Record<string, Entry>> }> {
    static readonly Application = Application;
    static readonly Entry = Object.assign(Entry, { of: entryOf });
    static readonly Coverage = Schema.Struct({ containers: Schema.Record(Schema.String, Schema.Natural), earlier: Schema.Natural, unopened: Schema.Natural });
    static readonly empty = new InterfaceMap({ application: { builds: [], options: {}, cursors: {} }, containers: {} });

    // --- [LOOKUPS]

    static readonly #current = Function.memoize(({ application, containers }: InterfaceMap) => {
        const build = Array.head(application.builds);
        return { build, entries: Record.filter(containers, ({ container }) => Equal.equals(container.stats.lastBuild, build)) };
    });
    static readonly #menus = Function.memoize((map: InterfaceMap) => Record.filter(InterfaceMap.#current(map).entries, ({ container }) => container.kind === 'menu'));
    static readonly #known = Function.memoize((map: InterfaceMap) => {
        const { build, entries } = InterfaceMap.#current(map);
        const controls = Record.values(InterfaceMap.#menus(map)).flatMap((menu) => Record.values(menu.controls));
        const labels = controls.flatMap(({ label, retired }) => (Option.isSome(retired) ? [] : Option.toArray(label).flatMap(({ text, source }) => (source === 'recognized' ? [] : [text]))));
        return Record.isEmptyRecord(map.containers) ? Option.none() : Option.some({ build, containers: Record.keys(entries), labels: Array.dedupe(labels) });
    });
    static readonly #survey = Function.memoize((map: InterfaceMap) => {
        const { containers } = map;
        const { entries } = InterfaceMap.#current(map);
        const unopened = Record.toEntries(entries).flatMap(([container, { controls }]) =>
            Record.keys(
                Record.filter(
                    controls,
                    ({ retired, opens, label, kind, options }) => Option.isNone(retired) && ((kind === 'choice' && Option.isNone(options)) || Option.match(opens, { onSome: (target) => !Record.has(containers, target), onNone: () => Option.exists(label, ({ text }) => text.endsWith('…') || text.endsWith('...')) })),
                ),
            ).map((control) => ({ container, control })),
        );
        const coverage: typeof InterfaceMap.Coverage.Type = {
            containers: Record.map(
                Array.groupBy(Record.values(entries), ({ container }): string => container.kind),
                Array.length,
            ),
            earlier: Record.size(containers) - Record.size(entries),
            unopened: unopened.length,
        };
        return { coverage, unopened };
    });
    static readonly #byOpener = Function.memoize((map: InterfaceMap) => Record.fromEntries(Record.toEntries(map.containers).flatMap(([locator, stored]) => (stored.container.kind === 'menu' ? stored.container.openers.map(({ control }) => [control, { locator, entry: stored }] as const) : []))));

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
        const build = Array.head(this.application.builds);
        return Record.get(InterfaceMap.#byOpener(this), opener).pipe(Option.filter((menu) => Equal.equals(build, menu.entry.container.stats.lastBuild)));
    }

    route({ container, control }: typeof Opener.Type) {
        return Record.get(this.containers, container).pipe(
            Option.flatMap(({ controls }) => Record.get(controls, control)),
            Option.flatMap(({ route }) => Option.filter(route, ({ build }) => Equal.equals(Array.head(this.application.builds), build))),
            Option.flatMap(Struct.get('passed')),
        );
    }

    cursor(digest: string) {
        return Option.flatMap(Array.head(this.application.builds), (build) => Option.flatMap(Record.get(this.application.cursors, build), Record.get(digest)));
    }

    // --- [OBSERVING]

    observe(read: InterfaceSnapshot, user: { readonly username: string; readonly homedir: string }): readonly [readonly Change[], InterfaceMap] {
        return isStoredKind(read.kind) ? this.#remember(read, read.kind, user) : [[], this];
    }

    static #redact({ documents }: InterfaceSnapshot, { username, homedir }: Parameters<InterfaceMap['observe']>[1]) {
        const names = documents.flatMap((path) => [path, ...Array.takeRight(path.split('/').filter(String.isNonEmpty), 1).flatMap((base) => [base, base.replace(/(?<=.)\.[^.]*$/v, '')])]);
        const terms = Array.sortWith([...names, homedir, username].filter(String.isNonEmpty), String.length, Order.flip(Order.Number));
        const pattern = new RegExp.RegExp(`(?<!${WORD_CHAR.source})(?:${terms.map(RegExp.escape).join('|')})(?!${WORD_CHAR.source})`, 'gu');
        return Array.isReadonlyArrayEmpty(terms) ? Function.identity<string> : (text: string) => text.replaceAll(pattern, (found) => (found === homedir ? '~' : '<private>'));
    }

    static #carry(stored: Entry['controls'], read: InterfaceSnapshot, hide: (text: string) => string): Entry['controls'] {
        const left = Record.toEntries(stored).flatMap(([from, control]) => (control.positional && Option.isNone(control.retired) && !Record.has(read.controls, from) && !Equal.equals(control.stats.lastBuild, read.build) ? Option.toArray(control.frame).map((frame) => ({ from, control, frame })) : []));
        const arrivals = Array.isReadonlyArrayEmpty(left) ? [] : Record.toEntries(Record.filter(read.controls, ({ positional }, locator) => positional && !Record.has(stored, locator)));
        const moved = arrivals.reduce((taken, [locator, shape]) => {
            const hidden = { ...shape, help: Option.map(shape.help, hide) };
            const nearest = Option.flatMap(Record.get(read.layout, locator), ([[x, y], [width, height]]) => {
                const overlapping = left.filter(({ from, control, frame: [[x1, y1], [w1, h1]] }) => x1 < x + width && x < x1 + w1 && y1 < y + height && y < y1 + h1 && !HashMap.has(taken, from) && isAlike(control, hidden));
                const byDistance = Order.mapInput(Order.Number, ({ frame: [[x1, y1]] }: (typeof left)[number]) => Math.hypot(x1 - x, y1 - y));
                return Array.match(overlapping, { onEmpty: () => Option.none(), onNonEmpty: (near) => Option.some(Array.min(near, byDistance)) });
            });
            return Option.match(nearest, { onNone: () => taken, onSome: ({ from }) => HashMap.set(taken, from, locator) });
        }, HashMap.empty<string, string>());
        return HashMap.isEmpty(moved) ? stored : Record.mapKeys(stored, (from) => moved.pipe(HashMap.get(from), Option.getOrElse(Function.constant(from))));
    }

    static #miss(control: Control, { build, opened }: InterfaceSnapshot, scope: InterfaceSnapshot['conditions'], seenUnder: InterfaceSnapshot['conditions']): Result.Result<Control, Control> {
        const { stats } = control;
        const presence = Option.getOrElse(control.presence, () => ({ present: seenUnder, absent: [] }));
        const isExplained = Array.difference(scope, presence.present).some((condition) => presence.present.some((prior) => prior._tag === condition._tag && (prior._tag !== 'value' || condition._tag !== 'value' || prior.at === condition.at)));
        const unexplained = isExplained ? stats.unexplained : Array.take(Array.prepend(stats.unexplained, opened), RETIREMENT.misses);
        const missed = { ...control, presence: Option.some(isExplained ? { ...presence, absent: Array.union(presence.absent, scope) } : presence), stats: { ...stats, missed: stats.missed + 1, unexplained } };
        const isWorn = !stats.persistent && unexplained.length >= RETIREMENT.misses && Array.dedupe(unexplained).length >= RETIREMENT.openings;
        return !isExplained && (isWorn || !Equal.equals(stats.lastBuild, build)) ? Result.fail({ ...missed, retired: build }) : Result.succeed(missed);
    }

    static #compare(at: string, before: Option.Option<Control>, control: Control): readonly Change[] {
        return Option.match(before, {
            onNone: () => [Change.Appeared({ at })],
            onSome: (prior) => {
                const from = Option.map(prior.label, Struct.get('text'));
                const to = Option.map(control.label, Struct.get('text'));
                const isSame = isSameShape(prior, control) && !Option.exists(control.options, (listed) => Array.isArray(listed) && !Option.contains(prior.options, listed));
                return [...(Option.isSome(prior.retired) ? [Change.Appeared({ at })] : []), ...(Equal.equals(from, to) ? [] : [Change.Relabeled({ at, from, to })]), ...(isSame ? [] : [Change.Changed({ at })])];
            },
        });
    }

    #remember(read: InterfaceSnapshot, kind: typeof StoredKind.Type, user: Parameters<InterfaceMap['observe']>[1]): readonly [readonly Change[], InterfaceMap] {
        const { at, build, container, opened } = read;
        const hide = InterfaceMap.#redact(read, user);
        const hideValue = (value: typeof InterfaceElement.Scalar.Type) => (Predicate.isString(value) ? hide(value) : value);
        const scope: InterfaceSnapshot['conditions'] = read.conditions.map(Condition.matchOrElse({ value: (condition) => ({ ...condition, value: hideValue(condition.value) }) }, Function.identity));
        const isKnownBuild = Option.isNone(build) || Equal.equals(Array.head(this.application.builds), build);
        const application = isKnownBuild ? this.application : { ...this.application, builds: Array.take(Array.union(Option.toArray(build), this.application.builds), HISTORY.builds) };
        const held = Record.get(this.containers, container);
        const { controls: stored, container: last } = Option.getOrElse(held, () => ({ controls: {}, container: { openers: [], readings: [], stats: undefined } }));
        const track = (prior?: Stats): Stats =>
            prior === undefined
                ? { seen: 1, missed: 0, first: at, last: at, lastOpened: opened, firstBuild: build, lastBuild: build, persistent: false, unexplained: [] }
                : { ...prior, seen: prior.seen + (DateTime.isGreaterThan(opened, prior.lastOpened) ? 1 : 0), last: at, lastOpened: DateTime.max(prior.lastOpened, opened), lastBuild: build };

        // --- [CONTROLS]

        const carried = InterfaceMap.#carry(stored, read, hide);
        const seen = Record.map(read.controls, (shape, locator): Control => {
            const before = Record.get(carried, locator);
            const prior = Option.getOrUndefined(before);
            return {
                ...shape,
                label: Option.map(shape.label, (label) => ({ ...label, text: hide(label.text) })),
                help: Option.map(shape.help, hide),
                options: Option.map(shape.options, (raw) => {
                    const listed = raw.map(hide);
                    const varies = Option.exists(before, ({ options, stats }) => Option.exists(options, (known) => !Equal.equals(known, listed) && (!Array.isArray(known) || Equal.equals(stats.lastBuild, build))));
                    return varies ? { count: listed.length } : listed;
                }),
                opens: Option.firstSomeOf([shape.opens, Option.flatMap(before, Struct.get('opens'))]),
                frame: Record.get(read.layout, locator),
                value: Option.map(Record.get(read.values, locator), hideValue),
                presence: Option.map(Option.flatMap(before, Struct.get('presence')), Struct.evolve({ present: Array.union(scope) })),
                stats: track(prior && { ...prior.stats, persistent: prior.stats.persistent || Option.isSome(prior.retired) }),
                retired: Option.none(),
                route: Option.flatMap(before, Struct.get('route')),
            };
        });
        const recent = Array.take(application.builds, RETIREMENT.builds);
        const readings = Map.groupBy(last.readings, (reading) => DateTime.toEpochMillis(reading.at));
        const absent = Record.filter(carried, ({ retired }, locator) => !Record.has(read.controls, locator) && !Option.exists(retired, (under) => !recent.includes(under)));
        const [lasting, retiring] = Record.partition(absent, (control) => (read.truncated || Option.isSome(control.retired) ? Result.succeed(control) : InterfaceMap.#miss(control, read, scope, (readings.get(DateTime.toEpochMillis(control.stats.last)) ?? []).flatMap(Struct.get('conditions')))));
        const controls = { ...seen, ...lasting, ...(Option.isSome(build) && retiring) };

        // --- [CONTAINER]

        const cause = last.stats !== undefined && DateTime.isLessThanOrEqualTo(opened, last.stats.lastOpened) ? Option.none() : read.opener;
        const openers = Option.match(cause, {
            onNone: () => last.openers,
            onSome: (by) => {
                const [prior, others] = Array.partition(last.openers, (opener) => (opener.container === by.container && opener.control === by.control ? Result.succeed(opener.stats) : Result.fail(opener)));
                return Array.take([{ ...by, stats: track(prior[0]) }, ...others], HISTORY.openers);
            },
        });
        const retained = new Set(Record.values(controls).flatMap(({ presence, retired, stats }) => (Option.isNone(presence) && Option.isNone(retired) ? [DateTime.toEpochMillis(stats.last)] : [])));
        const next: InterfaceMap['containers'] = {
            ...this.containers,
            [container]: {
                container: { kind, ...Struct.pick(read, ['modal', 'layer', 'size', 'default', 'cancel', 'close']), title: Option.map(read.title, hide), openers, stats: track(last.stats), readings: [{ at, conditions: scope }, ...last.readings.filter((reading) => retained.has(DateTime.toEpochMillis(reading.at)))] },
                controls,
            },
        };
        const linked = Option.flatMap(cause, (by) => {
            const opens = controlAt(by).key('opens');
            return opens.getResult(next).pipe(
                Option.getSuccess,
                Option.filter((known) => by.container !== container && !Option.contains(known, container)),
                Option.map(() => opens.replace(Option.some(container), next)),
            );
        });
        const changes = Record.collect(seen, (locator, control) => InterfaceMap.#compare(locator, Record.get(carried, locator), control)).flat();
        return [[...(Option.isNone(held) ? [Change.Appeared({ at: container })] : []), ...changes, ...Record.keys(retiring).map((locator) => Change.Retired({ at: locator }))], new InterfaceMap({ application, containers: Option.getOrElse(linked, () => next) })];
    }

    // --- [LEARNING]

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
            (seen.some(([locator, stated]) => !held.pipe(HashMap.get(locator), Option.contains(stated))) ? build : Option.none()).pipe(
                Option.match({ onNone: () => this, onSome: (at) => new InterfaceMap({ containers: this.containers, application: { ...this.application, options: { ...Record.filter(this.application.options, (_, under) => builds.includes(under)), [at]: Array.fromIterable(learned) } } }) }),
            ),
        ];
    }

    prove({ at, from, outcome }: { readonly at: typeof Opener.Type; readonly from: typeof StartingRoute.Type; readonly outcome: (typeof Action.Outcome.Type)['outcomes'][number] }): InterfaceMap {
        const build = Array.head(this.application.builds);
        const path = controlAt(at).key('route');
        return Option.match(
            Option.all({
                attempt: Result.match(outcome, {
                    onSuccess: ({ proof, route, tried }) =>
                        Option.map(Option.liftPredicate(proof, isProven), () => ({
                            passed: Option.liftPredicate(route?._tag ?? 'accessibility', isStartingRoute).pipe(
                                Option.getOrElse(() => from),
                                Option.some,
                            ),
                            failed: tried.map(Struct.get('route')),
                        })),
                    onFailure: () => Option.some({ passed: Option.none<typeof StartingRoute.Type>(), failed: Array.drop(Action.RouteKind.literals, Action.RouteKind.literals.indexOf(from)) }),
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

    observePointer(pointer: typeof InterfaceTree.Pointer.Type | undefined): InterfaceMap {
        const { builds, cursors } = this.application;
        return Option.match(Option.all({ build: Array.head(builds), tool: Option.fromUndefinedOr(pointer?.tool), cursor: Option.filterMap(Option.fromUndefinedOr(pointer?.cursor), Filter.tagged('custom')) }), {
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
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isStartingRoute = Schema.is(StartingRoute);
const isProven = Schema.is(Action.StepOutcome.fields.proof.pick(['accepted', 'change', 'value', 'scrollLimit']));
const isStoredKind = Schema.is(StoredKind);
const isSameShape = Schema.toEquivalence(InterfaceSnapshot.fields.controls.value.mapFields(Struct.omit(['label', 'options', 'opens'])));
const isAlike = Schema.toEquivalence(InterfaceSnapshot.fields.controls.value.mapFields(Struct.pick(['parent', 'role', 'kind', 'help'])));
const controlAt = ({ container, control }: typeof Opener.Type) => Optic.id<InterfaceMap['containers']>().at(container).key('controls').at(control);
const describedOptions = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls').forEach((control) => control.optionalKey('options').notUndefined()));

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceMap };
