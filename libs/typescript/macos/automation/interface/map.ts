import { Array, Data, DateTime, Effect, Equal, Filter, Function, HashMap, Number, Optic, Option, Order, Predicate, Record, RegExp, Result, Schema, String, Struct } from 'effect';
import { Action } from '#/action';
import { AutomationError } from '#/errors';
import { InterfaceDescription } from '#/interface/description';
import { InterfaceElement } from '#/interface/element';
import { InterfaceSnapshot } from '#/interface/snapshot';
import type { InterfaceTree } from '#/interface/tree';

// --- [VALUES] --------------------------------------------------------------------------

const POLICY = { significance: 0.05, builds: 8, retiredBuilds: 2, openers: 4 } as const;
const WORD_CHAR = /[\p{L}\p{M}\p{N}]/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Policy = { readonly [K in keyof typeof POLICY]?: number };
type User = typeof InterfaceSnapshot.User.Type;

const Condition = InterfaceSnapshot.fields.conditions.value;
const Opener = InterfaceSnapshot.fields.opener.from.schema;
const StartingRoute = Action.RouteKind.pick(['accessibility', 'window']);
const StoredKind = InterfaceSnapshot.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt', 'menuBar', 'statusItem', 'menu']);

const Stats = Schema.Struct({
    seen: Schema.Natural,
    absent: Schema.Struct({ openings: Schema.Natural, chance: Schema.Finite, last: Schema.DateTimeUtcFromString }),
    first: Schema.DateTimeUtcFromString,
    last: Schema.DateTimeUtcFromString.pipe(Schema.overrideToEquivalence(() => Function.constTrue)),
    lastOpened: Schema.DateTimeUtcFromString,
    firstBuild: Schema.OptionFromOptionalKey(Schema.String),
    lastBuild: Schema.OptionFromOptionalKey(Schema.String),
});
type Stats = typeof Stats.Type;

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
                routes: Schema.toCodecJson(Schema.HashMap(Schema.OptionFromNullOr(Schema.String), Schema.Struct({ passed: Schema.OptionFromOptionalKey(StartingRoute), failed: Schema.Array(Action.RouteKind) }))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            }),
        ),
    });

const Entry = Condition.pipe(Schema.Array, entryOf);
type Entry = typeof Entry.Type;
type Control = Entry['controls'][string];

const Application = Schema.Struct({
    builds: Schema.Array(Schema.String),
    unversioned: Schema.optionalKey(Schema.Literal(true)),
    options: Schema.Record(Schema.String, Schema.Array(Schema.Tuple([InterfaceDescription.LocatorPath, InterfaceElement.cases.option.mapFields(Struct.omit(['_tag', 'ref', 'children']))]))),
    cursors: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Natural))),
});

const Proof = Schema.Struct({ address: Opener, outcome: Action.Outcome.fields.outcomes.value });

type Change = Data.TaggedEnum<{ Appeared: { readonly locator: string }; Changed: { readonly locator: string }; Relabeled: { readonly locator: string; readonly from: Option.Option<string>; readonly to: Option.Option<string> }; Retired: { readonly locator: string } }>;
const Change = Data.taggedEnum<Change>();

class InterfaceMap extends Data.Class<{ readonly application: typeof Application.Type; readonly containers: Readonly<Record<string, Entry>> }> {
    static readonly Application = Application;
    static readonly Entry = Object.assign(Entry, { of: entryOf });
    static readonly Proof = Proof;
    static readonly Coverage = Schema.Struct({ containers: Schema.Record(Schema.String, Schema.Natural), earlier: Schema.Natural, unopened: Schema.Natural });
    static readonly empty = new InterfaceMap({ application: { builds: [], options: {}, cursors: {} }, containers: {} });

    // --- [LOOKUP]

    get build() {
        return this.application.unversioned === true ? Option.none<string>() : Array.head(this.application.builds);
    }

    get cachedContainers() {
        const labels = Record.values(InterfaceMap.#menus(this)).flatMap(({ controls }) => Record.values(controls).flatMap(({ label, retired }) => (Option.isNone(retired) && Option.isSome(label) && label.value.source !== 'recognized' ? [label.value.text] : [])));
        return Record.isEmptyRecord(this.containers) ? Option.none() : Option.some({ build: this.build, containers: Record.keys(InterfaceMap.#entries(this)), labels: Array.dedupe(labels) });
    }

    get unopened() {
        return Record.toEntries(InterfaceMap.#entries(this)).flatMap(([container, { controls }]) =>
            Record.toEntries(controls).flatMap(([control, { retired, opens, label, kind, options }]) => {
                const isUnread = (kind === 'choice' && Option.isNone(options)) || Option.match(opens, { onSome: (target) => !Record.has(this.containers, target), onNone: () => Option.exists(label, ({ text }) => text.endsWith('…') || text.endsWith('...')) });
                return Option.isNone(retired) && isUnread ? [{ container, control }] : [];
            }),
        );
    }

    get coverage(): typeof InterfaceMap.Coverage.Type {
        const entries = Record.values(InterfaceMap.#entries(this));
        const containers = Record.map(
            Array.groupBy(entries, ({ container }): string => container.kind),
            Array.length,
        );
        return { containers, earlier: Record.size(this.containers) - entries.length, unopened: this.unopened.length };
    }

    menu(opener: string) {
        const opened = Record.toEntries(InterfaceMap.#menus(this)).flatMap(([locator, entry]) => entry.container.openers.flatMap(({ control, stats }) => (control === opener ? [{ locator, entry, at: stats.lastOpened }] : [])));
        return Array.match(opened, { onEmpty: Option.none, onNonEmpty: Function.flow(Array.max(Order.mapInput(DateTime.Order, Struct.get('at'))), Option.some) });
    }

    route(address: typeof Opener.Type) {
        return Option.getSuccess(controlAt(address).key('routes').getResult(this.containers)).pipe(Option.flatMap(HashMap.get(this.build)), Option.flatMap(Struct.get('passed')));
    }

    toolsWithCursor(digest: string) {
        return Option.flatMap(this.build, (build) => Option.flatMap(Record.get(this.application.cursors, build), Record.get(digest)));
    }

    static readonly #entries = Function.memoize((map: InterfaceMap) => {
        const { build, containers } = map;
        return Record.filter(containers, ({ container }) => Equal.equals(container.stats.lastBuild, build));
    });

    static readonly #menus = Function.memoize((map: InterfaceMap) => Record.filter(InterfaceMap.#entries(map), ({ container }) => container.kind === 'menu'));

    // --- [OBSERVATION]

    observe(read: InterfaceSnapshot, user: User, policy: Policy = {}): readonly [readonly Change[], InterfaceMap] {
        const isLate = Option.exists(Record.get(this.containers, read.container), ({ container }) => DateTime.isGreaterThan(container.stats.last, read.at));
        return !isLate && isStoredKind(read.kind) ? this.#remember(read, read.kind, user, { ...POLICY, ...policy }) : [[], this];
    }

    static #redact({ documents }: InterfaceSnapshot, { username, fullName, homedir }: User) {
        const names = documents.flatMap((path) => [path, ...Array.takeRight(path.split('/').filter(String.isNonEmpty), 1).flatMap((base) => [base, base.replace(/(?<=.)\.[^.]*$/v, '')])]);
        const terms = Array.sortWith([...names, homedir, fullName, username].filter(String.isNonEmpty), String.length, Order.flip(Order.Number));
        const pattern = new RegExp.RegExp(`(?<!${WORD_CHAR.source})(?:${terms.map(RegExp.escape).join('|')})(?!${WORD_CHAR.source})`, 'gu');
        return Array.isReadonlyArrayEmpty(terms) ? Function.identity<string> : (text: string) => text.replaceAll(pattern, (term) => (term === homedir ? '~' : '<private>'));
    }

    static #matchPositional(stored: Entry['controls'], read: InterfaceSnapshot, redact: (text: string) => string): Entry['controls'] {
        const unmatched = Record.toEntries(stored).flatMap(([from, control]) => (control.positional && Option.isNone(control.retired) && !Record.has(read.controls, from) && !Equal.equals(control.stats.lastBuild, read.build) ? Option.toArray(control.frame).map((frame) => ({ from, control, frame })) : []));
        const newControls = Array.isReadonlyArrayEmpty(unmatched) ? [] : Record.toEntries(Record.filter(read.controls, ({ positional }, locator) => positional && !Record.has(stored, locator)));
        const newLocators = newControls.reduce((assigned, [locator, shape]) => {
            const hidden = { ...shape, help: Option.map(shape.help, redact) };
            const nearest = Option.flatMap(Record.get(read.layout, locator), (area) => {
                const [[x, y]] = area;
                const overlapping = unmatched.filter(({ from, control, frame }) => InterfaceElement.intersects(area, frame) && !HashMap.has(assigned, from) && isAlike(control, hidden));
                const byDistance = Order.mapInput(Order.Number, ({ frame: [[x1, y1]] }: (typeof unmatched)[number]) => Math.hypot(x1 - x, y1 - y));
                return Array.match(overlapping, { onEmpty: () => Option.none(), onNonEmpty: (near) => Option.some(Array.min(near, byDistance)) });
            });
            return Option.match(nearest, { onNone: () => assigned, onSome: ({ from }) => HashMap.set(assigned, from, locator) });
        }, HashMap.empty<string, string>());
        return HashMap.isEmpty(newLocators) ? stored : Record.mapKeys(stored, (from) => newLocators.pipe(HashMap.get(from), Option.getOrElse(Function.constant(from))));
    }

    static #miss(control: Control, { build, opened }: InterfaceSnapshot, { conditions, before, significance }: { readonly conditions: InterfaceSnapshot['conditions']; readonly before: InterfaceSnapshot['conditions']; readonly significance: number }): Result.Result<Control, Control> {
        const { lastOpened, lastBuild, absent } = control.stats;
        const presence = Option.getOrElse(control.presence, () => ({ present: before, absent: [] }));
        const isExplained = Array.difference(conditions, presence.present).some((condition) => presence.present.some((prior) => Equal.equals(subjectOf(prior), subjectOf(condition))));
        const isCounted = !isExplained && DateTime.isGreaterThan(opened, DateTime.max(lastOpened, absent.last));
        const counted = isCounted ? { openings: absent.openings + 1, chance: (absent.chance * (absent.openings + 1)) / (control.stats.seen + absent.openings + 2), last: opened } : absent;
        const missed = { ...control, presence: Option.some(isExplained ? { ...presence, absent: Array.union(presence.absent, conditions) } : presence), stats: { ...control.stats, absent: counted } };
        return !isExplained && (counted.chance <= significance || !Equal.equals(lastBuild, build)) ? Result.fail({ ...missed, retired: build }) : Result.succeed(missed);
    }

    static #compare(locator: string, before: Option.Option<Control>, control: Control): readonly Change[] {
        return Option.match(before, {
            onNone: () => [Change.Appeared({ locator })],
            onSome: (prior) => {
                const from = Option.map(prior.label, Struct.get('text'));
                const to = Option.map(control.label, Struct.get('text'));
                const isSame = isSameShape(prior, control) && !Option.exists(control.options, (listed) => Array.isArray(listed) && !Option.contains(prior.options, listed));
                return [...(Option.isSome(prior.retired) ? [Change.Appeared({ locator })] : []), ...(Equal.equals(from, to) ? [] : [Change.Relabeled({ locator, from, to })]), ...(isSame ? [] : [Change.Changed({ locator })])];
            },
        });
    }

    #remember(read: InterfaceSnapshot, kind: typeof StoredKind.Type, user: User, { significance, builds, retiredBuilds, openers: openerLimit }: Required<Policy>): readonly [readonly Change[], InterfaceMap] {
        const { build, container, opened } = read;
        const redact = InterfaceMap.#redact(read, user);
        const redactValue = (value: typeof InterfaceElement.Scalar.Type) => (Predicate.isString(value) ? redact(value) : value);
        const conditions: InterfaceSnapshot['conditions'] = read.conditions.map(Condition.matchOrElse({ value: (condition) => ({ ...condition, value: redactValue(condition.value) }) }, Function.identity));
        const versioned = { ...Struct.omit(this.application, ['unversioned']), ...(Option.isNone(build) && Array.isReadonlyArrayNonEmpty(this.application.builds) && { unversioned: true as const }), builds: Array.take(Array.union(Option.toArray(build), this.application.builds), builds) };
        const application = Equal.equals(this.build, build) ? this.application : versioned;
        const storedEntry = Record.get(this.containers, container);
        const { controls: stored, container: last } = Option.getOrElse(storedEntry, () => ({ controls: {}, container: { openers: [], readings: [], stats: undefined } }));
        const nextStats = (prior?: Stats): Stats =>
            prior === undefined
                ? { seen: 1, absent: { openings: 0, chance: 1, last: opened }, first: read.at, last: read.at, lastOpened: opened, firstBuild: build, lastBuild: build }
                : { ...prior, seen: prior.seen + (DateTime.isGreaterThan(opened, prior.lastOpened) ? 1 : 0), absent: { ...prior.absent, chance: 1 }, last: read.at, lastOpened: DateTime.max(prior.lastOpened, opened), lastBuild: build };
        const matchedControls = InterfaceMap.#matchPositional(stored, read, redact);
        const readControls = Record.map(read.controls, (shape, locator): Control => {
            const before = Record.get(matchedControls, locator);
            return {
                ...shape,
                label: Option.map(shape.label, (label) => ({ ...label, text: redact(label.text) })),
                labels: Option.map(shape.labels, Array.map(redact)),
                section: Option.map(shape.section, redact),
                help: Option.map(shape.help, redact),
                options: Option.map(shape.options, (raw) => {
                    const listed = raw.map(redact);
                    const varies = Option.exists(before, ({ options, stats }) => Option.exists(options, (previous) => !Equal.equals(previous, listed) && (!Array.isArray(previous) || Equal.equals(stats.lastBuild, build))));
                    return varies ? { count: listed.length } : listed;
                }),
                opens: Option.firstSomeOf([shape.opens, Option.flatMap(before, Struct.get('opens'))]),
                frame: Record.get(read.layout, locator),
                value: Option.map(Record.get(read.values, locator), redactValue),
                presence: before.pipe(Option.flatMap(Struct.get('presence')), Option.map(Struct.evolve({ present: Array.union(conditions) }))),
                stats: nextStats(before.pipe(Option.map(Struct.get('stats')), Option.getOrUndefined)),
                retired: Option.none(),
                routes: Option.getOrUndefined(before)?.routes ?? HashMap.empty(),
            };
        });
        const recent = Array.take(application.builds, retiredBuilds);
        const now = DateTime.toEpochMillis(read.at);
        const readings = new Map(last.readings.map((reading) => [DateTime.toEpochMillis(reading.at), reading.conditions] as const));
        const absent = Record.filter(matchedControls, ({ retired }, locator) => !Record.has(read.controls, locator) && !Option.exists(retired, (retiredBuild) => !recent.includes(retiredBuild)));
        const [keptControls, retiring] = Record.partition(absent, (control) => {
            const at = DateTime.toEpochMillis(control.stats.last);
            const before = readings.get(at) ?? [];
            const isReplaced = at === now && Option.isNone(control.presence) && !Equal.equals(before, conditions);
            const kept = read.truncated && isReplaced ? { ...control, presence: Option.some({ present: before, absent: [] }) } : control;
            return read.truncated || Option.isSome(control.retired) ? Result.succeed(kept) : InterfaceMap.#miss(control, read, { conditions, before, significance });
        });
        const controls = { ...readControls, ...keptControls, ...(Option.isSome(build) && retiring) };
        const cause = last.stats !== undefined && DateTime.isLessThanOrEqualTo(opened, last.stats.lastOpened) ? Option.none() : read.opener;
        const openers = Option.match(cause, {
            onNone: () => last.openers,
            onSome: (opener) => {
                const [prior, others] = Array.partition(last.openers, (previous) => (previous.container === opener.container && previous.control === opener.control ? Result.succeed(previous.stats) : Result.fail(previous)));
                return Array.take([{ ...opener, stats: nextStats(prior[0]) }, ...others], openerLimit);
            },
        });
        const retained = new Set(Record.values(controls).flatMap(({ presence, retired, stats }) => (Option.isNone(presence) && Option.isNone(retired) ? [DateTime.toEpochMillis(stats.last)] : [])));
        const next: InterfaceMap['containers'] = {
            ...this.containers,
            [container]: {
                container: {
                    kind,
                    ...Struct.pick(read, ['modal', 'layer', 'size', 'default', 'cancel', 'close']),
                    title: Option.map(read.title, redact),
                    openers,
                    stats: nextStats(last.stats),
                    readings: [{ at: read.at, conditions }, ...last.readings.filter(({ at }) => DateTime.toEpochMillis(at) !== now && retained.has(DateTime.toEpochMillis(at)))],
                },
                controls,
            },
        };
        const linked = Option.flatMap(cause, (opener) => {
            const opens = controlAt(opener).key('opens');
            return opens.getResult(next).pipe(
                Option.getSuccess,
                Option.filter((target) => opener.container !== container && !Option.contains(target, container)),
                Option.map(() => opens.replace(Option.some(container), next)),
            );
        });
        const changes = Record.collect(readControls, (locator, control) => InterfaceMap.#compare(locator, Record.get(matchedControls, locator), control)).flat();
        return [[...(Option.isNone(storedEntry) ? [Change.Appeared({ locator: container })] : []), ...changes, ...Record.keys(retiring).map((locator) => Change.Retired({ locator }))], new InterfaceMap({ application, containers: Option.getOrElse(linked, () => next) })];
    }

    // --- [LEARNING]

    rememberOptions(described: InterfaceDescription): readonly [InterfaceDescription, InterfaceMap] {
        const { build } = this;
        const { builds } = this.application;
        const storedOptions = Option.flatMap(build, (newest) => Record.get(this.application.options, newest)).pipe(Option.getOrElse(Array.empty), HashMap.fromIterable);
        const selectedOptions = described.containers
            .flatMap(Struct.get('controls'))
            .flatMap(({ value, options = [] }) => options.filter(({ label }) => Option.contains(InterfaceElement.textOf(value), label)))
            .map(({ locator, ...option }) => [locator, option] as const);
        const learned = HashMap.setMany(storedOptions, selectedOptions);
        return [
            InterfaceDescription.make(describedOptions.modifyAll(Array.map(Array.map((option) => ({ ...option, ...learned.pipe(HashMap.get(option.locator), Option.getOrUndefined) }))))(described)),
            (selectedOptions.some(([locator, option]) => !storedOptions.pipe(HashMap.get(locator), Option.contains(option))) ? build : Option.none()).pipe(
                Option.match({ onNone: () => this, onSome: (newest) => new InterfaceMap({ containers: this.containers, application: { ...this.application, options: { ...Record.filter(this.application.options, (_, storedBuild) => builds.includes(storedBuild)), [newest]: Array.fromIterable(learned) } } }) }),
            ),
        ];
    }

    recordRoute({ address, outcome }: typeof Proof.Type): InterfaceMap {
        const { build } = this;
        const path = controlAt(address).key('routes');
        const attempt = Result.getSuccess(outcome).pipe(
            Option.map(({ proof, route, tried }) => ({ passed: Option.liftPredicate(route?._tag, isStartingRoute).pipe(Option.filter(() => isProven(proof))), failed: tried.filter(({ failure }) => !isUncertain(failure)).map(Struct.get('route')) })),
            Option.filter(({ passed, failed }) => Option.isSome(passed) || Array.isReadonlyArrayNonEmpty(failed)),
        );
        return Option.match(Option.all({ attempt, routes: Option.getSuccess(path.getResult(this.containers)) }), {
            onNone: () => this,
            onSome: ({ attempt: { passed, failed }, routes }) => {
                const prior = HashMap.get(routes, build);
                const remembered = Option.flatMap(prior, Struct.get('passed')).pipe(Option.filter((previous) => !failed.includes(previous)));
                const best = Option.orElse(passed, () => remembered);
                const failures = Array.union(Option.match(prior, { onNone: Array.empty, onSome: Struct.get('failed') }), failed);
                const retained = HashMap.filter(routes, (_, version) => Option.isNone(version) || this.application.builds.includes(version.value));
                const next = HashMap.set(retained, build, { passed: best, failed: Array.difference(failures, Option.toArray(best)) });
                return new InterfaceMap({ application: this.application, containers: path.replace(next, this.containers) });
            },
        });
    }

    observePointer(pointer: typeof InterfaceTree.Pointer.Type | undefined): InterfaceMap {
        const { builds, cursors } = this.application;
        return Option.match(Option.all({ build: this.build, tool: Option.fromUndefinedOr(pointer?.tool), cursor: Option.filterMap(Option.fromUndefinedOr(pointer?.cursor), Filter.tagged('custom')) }), {
            onNone: () => this,
            onSome: ({ build, tool, cursor: { digest } }) =>
                new InterfaceMap({
                    containers: this.containers,
                    application: {
                        ...this.application,
                        cursors: Record.makeReducerUnion(Record.makeReducerUnion(Record.makeReducerUnion(Number.ReducerSum))).combine(
                            Record.filter(cursors, (_, storedBuild) => builds.includes(storedBuild)),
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
const isUncertain = AutomationError.hasReason('atCapacity', 'cancelled', 'circuitOpen', 'deadlineExpired', 'ended', 'pastReplyDeadline', 'unanswered', 'unansweredMayHaveRun', 'unresponsive');
const isStoredKind = Schema.is(StoredKind);
const subjectOf = Condition.matchOrElse({ value: (condition): readonly string[] => [condition._tag, condition.at] }, ({ _tag }) => [_tag]);
const isSameShape = Schema.toEquivalence(InterfaceSnapshot.fields.controls.value.mapFields(Struct.omit(['label', 'options', 'opens'])));
const isAlike = Schema.toEquivalence(InterfaceSnapshot.fields.controls.value.mapFields(Struct.pick(['parent', 'role', 'kind', 'help'])));
const controlAt = ({ container, control }: typeof Opener.Type) => Optic.id<InterfaceMap['containers']>().at(container).key('controls').at(control);

const describedOptions = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls').forEach((control) => control.optionalKey('options').notUndefined()));

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceMap };
