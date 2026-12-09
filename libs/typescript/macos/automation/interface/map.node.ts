import { type UserInfo, userInfo } from 'node:os';
import { basename, extname, join } from 'node:path';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Array, Boolean, Context, Data, DateTime, Duration, Effect, Equal, Filter, Function, HashMap, Layer, Match, Number, Optic, Option, Predicate, RcMap, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, String, Struct, SubscriptionRef, SynchronizedRef, UndefinedOr } from 'effect';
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
const RETIREMENT = { misses: 3, revisions: 2 } as const;
const STATIC = Struct.keys(Struct.omit(Element.ControlDescriptor.fields, ['label', 'help', 'options', 'opens']));
const ALIKE = ['parent', 'role', 'kind', 'help'] as const;
const WORD_CHAR = /[\p{L}\p{M}\p{N}]/u;
const ASCII_WORD = Uint8Array.from({ length: 128 }, (_, code) => (/^[0-9A-Za-z]$/u.test(globalThis.String.fromCharCode(code)) ? 1 : 0));
const EMPTY_CHANGES: readonly Change[] = [];
const EMPTY_STRING_RECORD: Readonly<Record<string, string>> = {};
const EMPTY_CONTROLS: Entry['controls'] = {};
const EMPTY_MISSED: Readonly<Record<string, { readonly control: Entry['controls'][string]; readonly changes: readonly Change[] }>> = {};

// --- [MODELS] --------------------------------------------------------------------------

const PROVEN = Action.Outcome.fields.outcomes.value.success.fields.proof.pick(['accepted', 'change', 'value', 'scrollLimit']);
const isProven = Schema.is(PROVEN);
const Remembered = Element.Observation.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt', 'menuBar', 'statusItem', 'menu']);
const isRemembered = Schema.is(Remembered);
class Stats extends Schema.Opaque<Stats>()(
    Schema.Struct({
        seen: Schema.Natural,
        missed: Schema.Natural,
        first: Schema.DateTimeUtcFromString,
        last: Schema.DateTimeUtcFromString,
        revision: Schema.DateTimeUtcFromString,
        since: Schema.OptionFromOptionalKey(Schema.String),
        verified: Schema.OptionFromOptionalKey(Schema.String),
        persistent: Schema.Boolean,
        unexplained: Schema.Array(Schema.DateTimeUtcFromString),
    }),
) {}
const STATS_STATIC = Struct.keys(Struct.omit(Stats.fields, ['last', 'missed']));
const entry = <Atoms extends Schema.Top>(atoms: Atoms) =>
    Schema.Struct({
        container: Schema.Struct({
            kind: Remembered,
            ...Struct.pick(Element.Observation.fields, ['title', 'modal', 'layer', 'size', 'default', 'cancel', 'close']),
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
                presence: Schema.OptionFromOptionalKey(Schema.Struct({ present: atoms, absent: atoms })),
                stats: Stats,
                retired: Schema.OptionFromOptionalKey(Schema.String),
                route: Schema.OptionFromOptionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), passed: Schema.OptionFromOptionalKey(Action.Route.Kind), failed: Schema.Array(Action.Route.Kind) })),
            }),
        ),
    });
class Entry extends Schema.Opaque<Entry>()(Element.Condition.pipe(Schema.Array, entry)) {}
const CONTAINER_STATIC = Struct.keys(Struct.omit(Entry.fields.container.fields, ['stats', 'scopes']));
const CONTROL_STATIC = Struct.keys(Struct.omit(Entry.fields.controls.value.fields, ['stats']));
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
            const atomAt = (at: number) => Array.get(conditions, at);
            const resolved = Option.all({
                scopes: Option.all(container.scopes.map(({ atoms }) => Option.all(atoms.map(atomAt)))),
                controls: Option.all(
                    Record.map(controls, (control) =>
                        Option.match(control.presence, {
                            onNone: () => Option.some({ ...control, presence: Option.none() }),
                            onSome: ({ present, absent }) => Option.all({ present: Option.all(present.map(atomAt)), absent: Option.all(absent.map(atomAt)) }).pipe(Option.map((resolvedPresence) => ({ ...control, presence: Option.some(resolvedPresence) }))),
                        }),
                    ),
                ),
            });
            return Option.match(resolved, {
                onNone: () => Effect.fail(new SchemaIssue.InvalidValue({ message: `condition index out of bounds (length ${conditions.length})` }, interned, options)),
                onSome: ({ scopes, controls: nextControls }) =>
                    Effect.succeed({
                        container: { ...container, scopes: Array.zipWith(container.scopes, scopes, (scope, atoms) => ({ ...scope, atoms })) },
                        controls: nextControls,
                    }),
            });
        }),
        encode: SchemaGetter.transform(({ container, controls }) => {
            const conditions = Array.dedupe([...container.scopes.flatMap(Struct.get('atoms')), ...Array.getSomes(Record.values(controls).map(Struct.get('presence'))).flatMap(({ present, absent }) => [...present, ...absent])]);
            const positions = HashMap.fromIterable(conditions.map((atom, at) => [atom, at] as const));
            const place = Array.map((atom: typeof Element.Condition.Type) => positions.pipe(HashMap.get(atom), Option.getOrThrow));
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
const catalog = Catalog.make({ tables: [applications, containers] });
const Change = Data.taggedEnum<Change>();

class InterfaceMap extends Data.Class<{ readonly application: ApplicationState; readonly containers: Readonly<Record<string, Entry>> }> {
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
    static readonly #survey = Function.memoize(({ application, containers: held }: InterfaceMap) => {
        const build = Array.head(application.builds);
        const current = Record.filter(held, ({ container }) => Equal.equals(build, container.stats.verified));
        const unopened = Record.toEntries(current)
            .flatMap(([container, { controls }]) => Record.toEntries(controls).map(([control, stored]) => ({ container, control, stored })))
            .filter(
                ({ stored: { retired, opens, label, kind, options } }) =>
                    Option.isNone(retired) &&
                    ((kind === 'choice' && Option.isNone(options)) ||
                        Option.match(opens, {
                            onSome: (target) => !Record.has(held, target),
                            onNone: () => Option.exists(label, ({ text }) => text.endsWith('…') || text.endsWith('...')),
                        })),
            )
            .map(({ container, control }) => ({ container, control }));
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
        return InterfaceMap.#survey(this).coverage;
    }

    get unopened() {
        return InterfaceMap.#survey(this).unopened;
    }

    menu(opener: string) {
        return Record.get(InterfaceMap.#byOpener(this), opener).pipe(
            Option.flatMap((locator) =>
                Record.get(this.containers, locator).pipe(
                    Option.filter((stored) => Equal.equals(Array.head(this.application.builds), stored.container.stats.verified)),
                    Option.map((stored) => ({ locator, entry: stored })),
                ),
            ),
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
        return isRemembered(read.kind)
            ? (() => {
                  const { build, container, opened, kind } = read;
                  const { homedir } = user;
                  const hide = Array.isReadonlyArrayNonEmpty(read.documents)
                      ? redactWith(
                            [...new Set([...documentTerms(read.documents), ...userTerms(user)])].sort((a, b) => b.length - a.length),
                            homedir,
                        )
                      : userRedactor(user);
                  const hideValue = (value: typeof Element.Value.Type) => (Predicate.isString(value) ? hide(value) : value);
                  const scope: (typeof Element.Observation.Type)['conditions'] = read.conditions.map(Element.Condition.matchOrElse({ value: (atom) => ({ ...atom, value: hideValue(atom.value) }) }, Function.identity));
                  const buildTag = Option.getOrUndefined(build);
                  const builds = buildTag !== undefined && Option.getOrUndefined(Array.head(this.application.builds)) === buildTag ? this.application.builds : Array.take(Array.dedupe([...Option.toArray(build), ...this.application.builds]), HISTORY.builds);
                  const application = builds === this.application.builds || Equal.equals(builds, this.application.builds) ? this.application : { ...this.application, builds };
                  const held = Record.get(this.containers, container);
                  const { controls: stored, container: last } = Option.getOrElse(held, (): Pick<Entry, 'controls'> & { readonly container: Pick<Entry['container'], 'openers' | 'scopes'> } => ({ controls: {}, container: { openers: [], scopes: [] } }));
                  const cause: typeof read.opener = Option.exists(held, (prior) => !DateTime.isGreaterThan(opened, prior.container.stats.revision)) ? Option.none() : read.opener;
                  const record = (stats: Option.Option<Entry['container']['stats']>) =>
                      Option.match(stats, {
                          onNone: () => ({ seen: 1, missed: 0, first: read.at, last: read.at, revision: opened, since: build, verified: build, persistent: false, unexplained: [] }),
                          onSome: (prior) => ({ ...prior, seen: prior.seen + (DateTime.isGreaterThan(opened, prior.revision) ? 1 : 0), last: read.at, revision: DateTime.max(prior.revision, opened), verified: build }),
                      });
                  const hasIncomingPositional = Record.some(read.controls, (rawShape, locator) => rawShape.positional && !Record.has(stored, locator));
                  const paired = hasIncomingPositional
                      ? Record.fromEntries(
                            Array.getSomes(
                                Array.mapAccum(
                                    Record.toEntries(read.controls)
                                        .filter(([locator, rawShape]) => rawShape.positional && !Record.has(stored, locator))
                                        .map(([locator, rawShape]) => [locator, { ...rawShape, help: Option.map(rawShape.help, hide), frame: Record.get(read.layout, locator) }] as const),
                                    Record.toEntries(stored).filter(([locator, control]) => !Record.has(read.controls, locator) && control.positional && Option.isNone(control.retired) && !Equal.equals(control.stats.verified, build)),
                                    (left, [locator, shape]) => {
                                        const best = Option.match(shape.frame, {
                                            onNone: () => Option.none<{ readonly at: string; readonly distance: number }>(),
                                            onSome: ([[x2, y2], [w2, h2]]) =>
                                                Array.reduce(left, Option.none<{ readonly at: string; readonly distance: number }>(), (current, [at, control]) =>
                                                    control.frame.pipe(
                                                        Option.filter(() => sameFields(ALIKE, control, shape)),
                                                        Option.match({
                                                            onNone: () => current,
                                                            onSome: ([[x1, y1], [w1, h1]]) => {
                                                                const overlaps = x1 < x2 + w2 && x2 < x1 + w1 && y1 < y2 + h2 && y2 < y1 + h1;
                                                                const distance = (x1 - x2) ** 2 + (y1 - y2) ** 2;
                                                                return overlaps && !Option.exists(current, (bestFrame) => bestFrame.distance <= distance) ? Option.some({ at, distance }) : current;
                                                            },
                                                        }),
                                                    ),
                                                ),
                                        });
                                        return Option.match(best, { onNone: () => [left, Option.none()] as const, onSome: ({ at }) => [left.filter(([remaining]) => remaining !== at), Option.some([locator, at] as const)] as const });
                                    },
                                )[1],
                            ),
                        )
                      : EMPTY_STRING_RECORD;
                  const seen = Record.map(read.controls, (rawShape, locator) => {
                      const label = Option.map(rawShape.label, ({ text, ...rest }) => ({ ...rest, text: hide(text) }));
                      const help = Option.map(rawShape.help, hide);
                      const rawOptions = Option.map(rawShape.options, Array.map(hide));
                      const frame = Record.get(read.layout, locator);
                      const value = Option.map(Record.get(read.values, locator), hideValue);
                      const sourceLocator = Record.has(paired, locator) ? (paired[locator] ?? locator) : locator;
                      const before = Record.has(stored, sourceLocator) ? stored[sourceLocator] : undefined;
                      const verified = before !== undefined && Option.getOrUndefined(before.stats.verified) === buildTag;
                      const priorOptions = before === undefined ? undefined : Option.getOrUndefined(before.options);
                      const options = Option.map(rawOptions, (listed) => (priorOptions !== undefined && !Equal.equals(priorOptions, listed) && (!Array.isArray(priorOptions) || verified) ? { count: listed.length } : listed));
                      const priorPresence = before === undefined ? undefined : Option.getOrUndefined(before.presence);
                      const fromLabel = before === undefined ? Option.none() : Option.map(before.label, Struct.get('text'));
                      const toLabel = Option.map(label, Struct.get('text'));
                      const sameLabel = Option.getOrUndefined(fromLabel) === Option.getOrUndefined(toLabel);
                      const changes =
                          before === undefined
                              ? [Change.Appeared({ at: locator })]
                              : (() => {
                                    const appeared = Option.isSome(before.retired);
                                    const relabeled = !sameLabel;
                                    const changed = !(sameFields(STATIC, before, rawShape) && Equal.equals(before.help, help) && (Equal.equals(before.options, options) || !Option.exists(options, Array.isArray)));
                                    return !appeared && !relabeled && !changed
                                        ? EMPTY_CHANGES
                                        : [...(appeared ? [Change.Appeared({ at: locator })] : EMPTY_CHANGES), ...(relabeled ? [Change.Relabeled({ at: locator, from: fromLabel, to: toLabel })] : EMPTY_CHANGES), ...(changed ? [Change.Changed({ at: locator })] : EMPTY_CHANGES)];
                                })();
                      const stats =
                          before === undefined
                              ? { seen: 1, missed: 0, first: read.at, last: read.at, revision: opened, since: build, verified: build, persistent: false, unexplained: [] }
                              : { ...before.stats, seen: before.stats.seen + (DateTime.isGreaterThan(opened, before.stats.revision) ? 1 : 0), last: read.at, revision: DateTime.max(before.stats.revision, opened), verified: build, persistent: before.stats.persistent || Option.isSome(before.retired) };
                      return {
                          control: {
                              ...rawShape,
                              label,
                              help,
                              options,
                              opens: Option.orElse(rawShape.opens, () => before?.opens ?? Option.none()),
                              frame,
                              value,
                              presence: priorPresence === undefined ? Option.none() : Option.some({ ...priorPresence, present: scope.length === 0 || Equal.equals(priorPresence.present, scope) ? priorPresence.present : Array.union(priorPresence.present, scope) }),
                              stats,
                              retired: Option.none(),
                              route: before?.route ?? Option.none(),
                          },
                          changes,
                      };
                  });
                  const recent = Array.take(application.builds, 2);
                  const moved = Record.isEmptyRecord(paired) ? undefined : new Set(Record.values(paired));
                  const absent = Record.filter(stored, (control, locator) => !Record.has(read.controls, locator) && !(moved?.has(locator) ?? false) && !Option.exists(control.retired, (under) => !recent.includes(under)));
                  const hasAbsent = !Record.isEmptyRecord(absent);
                  const scopesAt = hasAbsent
                      ? last.scopes.reduce((acc, { at, atoms }) => {
                            const millis = DateTime.toEpochMillis(at);
                            const existing = acc.get(millis);
                            return acc.set(millis, existing === undefined ? atoms : [...existing, ...atoms]);
                        }, new Map<number, readonly (typeof Element.Condition.Type)[]>())
                      : undefined;
                  const scopeWithKeys = hasAbsent ? scope.map((atom) => [atom, conditionKey(atom)] as const) : [];
                  const missed = hasAbsent
                      ? Record.map(absent, (control, locator) =>
                            Boolean.match(Option.isSome(control.retired) || read.truncated, {
                                onTrue: () => ({ control, changes: EMPTY_CHANGES }),
                                onFalse: () => {
                                    const seeded = Option.getOrElse(control.presence, () => ({ present: scopesAt?.get(DateTime.toEpochMillis(control.stats.last)) ?? [], absent: [] }));
                                    const presentKeys = new Set(seeded.present.map(conditionKey));
                                    const explained = scopeWithKeys.some(([atom, key]) => presentKeys.has(key) && !seeded.present.some((heldAtom) => Equal.equals(heldAtom, atom)));
                                    const unexplained = explained ? control.stats.unexplained : Array.take(Array.prepend(control.stats.unexplained, opened), RETIREMENT.misses);
                                    const retiring = !explained && (Option.getOrUndefined(control.stats.verified) !== buildTag || (!control.stats.persistent && unexplained.length >= RETIREMENT.misses && new Set(unexplained.map(DateTime.toEpochMillis)).size >= RETIREMENT.revisions));
                                    return {
                                        control: { ...control, presence: Option.some(explained ? { ...seeded, absent: Array.union(seeded.absent, scope) } : seeded), stats: { ...control.stats, missed: control.stats.missed + 1, unexplained }, retired: retiring ? build : Option.none() },
                                        changes: retiring ? [Change.Retired({ at: locator })] : EMPTY_CHANGES,
                                    };
                                },
                            }),
                        )
                      : EMPTY_MISSED;
                  const seenControls = Record.map(seen, Struct.get('control'));
                  const missedControls = hasAbsent ? Record.filterMap(missed, ({ control, changes }) => (Option.isNone(build) && changes.some(Change.$is('Retired')) ? Result.failVoid : Result.succeed(control))) : EMPTY_CONTROLS;
                  const controls = hasAbsent ? { ...seenControls, ...missedControls } : seenControls;
                  const retainedScopes = Array.isReadonlyArrayNonEmpty(last.scopes)
                      ? (() => {
                            const pending = new Set(
                                Record.values(controls)
                                    .filter((control) => Option.isNone(control.presence) && Option.isNone(control.retired))
                                    .map((control) => DateTime.toEpochMillis(control.stats.last)),
                            );
                            return [{ at: read.at, atoms: scope }, ...last.scopes.filter((reading) => pending.has(DateTime.toEpochMillis(reading.at)))];
                        })()
                      : [{ at: read.at, atoms: scope }];
                  const lead = Option.map(cause, (by) => ({
                      ...by,
                      stats: Array.findFirst(last.openers, (prior) => prior.container === by.container && prior.control === by.control).pipe(Option.map(Struct.get('stats')), record),
                  }));
                  const kept: Entry = {
                      container: {
                          kind,
                          modal: read.modal,
                          layer: read.layer,
                          size: read.size,
                          default: read.default,
                          cancel: read.cancel,
                          close: read.close,
                          title: Option.map(read.title, hide),
                          openers: Option.match(lead, {
                              onNone: () => last.openers,
                              onSome: (leader) =>
                                  Array.take(
                                      Array.dedupeWith([leader, ...last.openers], (left, right) => left.container === right.container && left.control === right.control),
                                      HISTORY.openers,
                                  ),
                          }),
                          stats: Option.map(held, (prior) => prior.container.stats).pipe(record),
                          scopes: retainedScopes,
                      },
                      controls,
                  };
                  const next = Record.set(this.containers, container, kept);
                  const linked = Option.filter(cause, (leading) => leading.container !== container).pipe(
                      Option.flatMap((by) =>
                          Record.get(next, by.container).pipe(
                              Option.flatMap((from) =>
                                  Option.filter(Record.get(from.controls, by.control), ({ opens }) => !Option.contains(opens, container)).pipe(Option.map((opener) => Record.set(next, by.container, { ...from, controls: Record.set(from.controls, by.control, { ...opener, opens: Option.some(container) }) }))),
                              ),
                          ),
                      ),
                  );
                  const seenChanges = Record.values(seen).flatMap(({ changes }) => changes);
                  const missedChanges = hasAbsent ? Record.values(missed).flatMap(({ changes }) => changes) : EMPTY_CHANGES;
                  return [[...(Option.isNone(held) ? [Change.Appeared({ at: container })] : EMPTY_CHANGES), ...seenChanges, ...missedChanges], new InterfaceMap({ application, containers: Option.getOrElse(linked, () => next) })];
              })()
            : [[], this];
    }

    learn(described: InterfaceDescription): readonly [InterfaceDescription, InterfaceMap] {
        const { builds } = this.application;
        const build = Array.head(builds);
        const held = Option.flatMap(build, (at) => Record.get(this.application.options, at)).pipe(Option.getOrElse(Array.empty), HashMap.fromIterable);
        const seen = described.containers
            .flatMap(Struct.get('controls'))
            .flatMap(({ value, options = [] }) => (value?._tag === 'text' ? options.filter(({ label }) => label === value.value) : []))
            .map(({ locator, ...stated }) => [locator, stated] as const);
        const learned = HashMap.union(held, HashMap.fromIterable(seen));
        const fresh = seen.some(([locator, stated]) => !held.pipe(HashMap.get(locator), Option.contains(stated)));
        const taught = fresh ? Option.map(build, (at) => new InterfaceMap({ containers: this.containers, application: { ...this.application, options: { ...Record.filter(this.application.options, (_, under) => builds.includes(under)), [at]: Array.fromIterable(learned) } } })) : Option.none();
        const enrich = controlOptions.modifyAll((option) => ({ ...option, ...learned.pipe(HashMap.get(option.locator), Option.getOrUndefined) }));
        return [InterfaceDescription.make(describedControls.modifyAll(Array.map(enrich))(described)), Option.getOrElse(taught, () => this)];
    }

    prove({ at, from, outcome }: { readonly at: typeof Element.Opener.Type; readonly from: typeof Action.Route.Kind.Type; readonly outcome: (typeof Action.Outcome.Type)['outcomes'][number] }): InterfaceMap {
        const build = Array.head(this.application.builds);
        const attempt = Result.match(outcome, {
            onSuccess: ({ proof, route, tried }) => (isProven(proof) ? Option.some({ passed: Option.some<typeof Action.Route.Kind.Type>(route?._tag ?? 'accessibility'), failed: tried.map(Struct.get('route')) }) : Option.none()),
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
        return Option.all({
            build: Array.head(this.application.builds),
            tool: Option.fromUndefinedOr(pointer?.tool),
            digest: Option.fromUndefinedOr(pointer?.cursor).pipe(Option.filterMap(Filter.tagged<NonNullable<(typeof Element.Pointer.Type)['cursor']>>()('custom')), Option.map(Struct.get('digest'))),
        }).pipe(
            Option.match({
                onNone: () => this,
                onSome: ({ build, tool, digest }) => {
                    const { builds, cursors } = this.application;
                    const held = Option.getOrElse(Record.get(cursors, build), Record.empty<string, Readonly<Record<string, number>>>);
                    const tools = Option.getOrElse(Record.get(held, digest), Record.empty<string, number>);
                    const counted = { ...held, [digest]: { ...tools, [tool]: Option.getOrElse(Record.get(tools, tool), () => 0) + 1 } };
                    return new InterfaceMap({ containers: this.containers, application: { ...this.application, cursors: { ...Record.filter(cursors, (_, at) => builds.includes(at)), [build]: counted } } });
                },
            }),
        );
    }

    // --- [STORAGE]

    static readonly Entry = Entry;
    static readonly Coverage = Coverage;
    static readonly catalog = catalog;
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
        const change = <A>(step: (map: InterfaceMap) => readonly [A, InterfaceMap]) =>
            SynchronizedRef.modifyEffect(state, (map) => {
                const [value, next] = step(map);
                const rows = Array.filterMap(Record.toEntries(next.containers), ([locator, body]) => {
                    const held = Option.getOrUndefined(Record.get(map.containers, locator));
                    const identical =
                        held !== undefined &&
                        (held === body ||
                            (sameFields(STATS_STATIC, held.container.stats, body.container.stats) &&
                                sameFields(CONTAINER_STATIC, held.container, body.container) &&
                                held.container.scopes.length === body.container.scopes.length &&
                                held.container.scopes.every((scope, at) => Equal.equals(scope.atoms, body.container.scopes[at]?.atoms)) &&
                                Record.keys(held.controls).length === Record.keys(body.controls).length &&
                                Record.toEntries(held.controls).every(([key, control]) => {
                                    const other = Option.getOrUndefined(Record.get(body.controls, key));
                                    return other !== undefined && sameFields(STATS_STATIC, control.stats, other.stats) && sameFields(CONTROL_STATIC, control, other);
                                })));
                    return identical ? Result.failVoid : Result.succeed({ bundle, language, locator, body });
                });
                const writes = [...(next.application === map.application ? [] : [Table.upsert(applications, [{ bundle, language, body: next.application }])]), ...(Array.isReadonlyArrayNonEmpty(rows) ? [Table.upsert(containers, rows)] : [])];
                return sql.withTransaction(Effect.all(writes)).pipe(Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(writes))), Effect.as([value, next] as const), Effect.provideContext(services));
            });
        return {
            present: SynchronizedRef.get(state),
            observe: Effect.fn('InterfaceMap.observe')(function* (read: typeof Element.Observation.Type) {
                const changes = yield* change((map) => map.observe(read, user));
                yield* Option.liftPredicate(changes, Array.isReadonlyArrayNonEmpty).pipe(
                    Option.map((listed) =>
                        Effect.annotateLogs(Effect.logDebug('interface map changed'), {
                            bundle,
                            language,
                            container: read.container,
                            kind: read.kind,
                            new: listed.some(({ at }) => at === read.container),
                            ...Record.fromEntries(
                                Map.groupBy(listed, Struct.get('_tag'))
                                    .entries()
                                    .map(([tag, group]) => [tag, group.length]),
                            ),
                        }),
                    ),
                    Effect.transposeOption,
                );
            }),
            learn: (described: InterfaceDescription) => change((map) => map.learn(described)),
            prove: (proofs: readonly Parameters<InterfaceMap['prove']>[0][]) => change((map) => [undefined, proofs.reduce((proven, proof) => proven.prove(proof), map)] as const),
            observePointer: (pointer: (typeof Element.InterfaceTree.Type)['pointer']) => change((map) => [undefined, map.observePointer(pointer)] as const),
        };
    });
    static readonly layer = (folder: string) => Layer.effect(InterfaceMap.Store, makeStore).pipe(Layer.provide(Catalog.layer(InterfaceMap.catalog, SqliteNode.layer({ filename: join(folder, 'map.sqlite') }))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const userTerms = Function.memoize((user: Pick<UserInfo<string>, 'username' | 'homedir'>): readonly string[] => [...new Set([user.homedir, user.username].filter(String.isNonEmpty))].sort((a, b) => b.length - a.length));
const documentTerms = Function.memoize((documents: readonly string[]): readonly string[] => [...new Set(documents.flatMap((path) => [path, basename(path), basename(path, extname(path))]).filter(String.isNonEmpty))]);
const redactWith = (texts: readonly string[], homedir: string): ((text: string) => string) => {
    const step = (text: string, cursor: number, acc: string): string => {
        const match = texts.reduce<{ readonly at: number; readonly term: string } | undefined>((best, term) => {
            const at = findNext(text, term, cursor);
            return at !== -1 && (best === undefined || at < best.at) ? { at, term } : best;
        }, undefined);
        return UndefinedOr.match(match, {
            onUndefined: () => (cursor === 0 ? text : `${acc}${text.slice(cursor)}`),
            onDefined: ({ at, term }) => step(text, at + term.length, `${acc}${text.slice(cursor, at)}${term === homedir ? '~' : '<private>'}`),
        });
    };
    return Array.isReadonlyArrayNonEmpty(texts) ? (text: string) => step(text, 0, '') : Function.identity<string>;
};
const userRedactor = Function.memoize((user: Pick<UserInfo<string>, 'username' | 'homedir'>): ((text: string) => string) => redactWith(userTerms(user), user.homedir));
const isWord = (text: string, index: number, reverse: boolean): boolean => {
    const code = text.charCodeAt(index);
    return code < 128
        ? ASCII_WORD[code] === 1
        : WORD_CHAR.test(
              Match.value({ reverse, code }).pipe(
                  Match.when({ reverse: true, code: (value) => index > 0 && Number.between(value, { minimum: 0xdc_00, maximum: 0xdf_ff }) }, () => text.slice(index - 1, index + 1)),
                  Match.when({ reverse: false, code: (value) => index + 1 < text.length && Number.between(value, { minimum: 0xd8_00, maximum: 0xdb_ff }) }, () => text.slice(index, index + 2)),
                  Match.orElse(() => text[index] ?? ''),
              ),
          );
};
const findNext = (text: string, term: string, start: number): number => {
    const found = text.indexOf(term, start);
    const afterAt = found + term.length;
    const boundaryHit = found !== -1 && ((found > 0 && isWord(text, found - 1, true)) || (afterAt < text.length && isWord(text, afterAt, false)));
    return boundaryHit ? findNext(text, term, found + 1) : found;
};
const sameFields = <K extends PropertyKey>(keys: readonly K[], left: Readonly<Record<K, unknown>>, right: Readonly<Record<K, unknown>>) => keys.every((key) => Equal.equals(left[key], right[key]));
const conditionKey = Element.Condition.matchOrElse({ value: ({ _tag, at }) => `${_tag}:${at}` }, ({ _tag }) => _tag);
const describedControls = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls'));
const controlOptions = Optic.id<InterfaceDescription['containers'][number]['controls'][number]>().optionalKey('options').notUndefined();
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
    const acquire = ({ instance, identifier, language }: Watched) => RcMap.get(driven, { instance, identifier, language }).pipe(Effect.tapError(Function.constant(RcMap.invalidate(driven, { instance, identifier, language }))));
    yield* server.observations.pipe(
        Stream.filterMap(({ instance, identifier, language, observation }) => (identifier === undefined ? Result.failVoid : Result.succeed({ watched: { instance, identifier, language }, observation }))),
        Stream.mapEffect(
            Effect.fnUntraced(
                function* ({ watched, observation }: { readonly watched: Watched; readonly observation: typeof Element.Observation.Type }) {
                    const opened = yield* acquire(watched);
                    yield* opened.observe(observation);
                },
                (effect, { watched }) => effect.pipe(Effect.scoped, Effect.ignore({ log: 'Warn', message: 'interface map observation failed' }), Effect.annotateLogs(watched)),
            ),
        ),
        Stream.runDrain,
        Effect.tapCause((cause) => Effect.logError('interface map observations ended', cause)),
        Effect.forkScoped,
    );
    return {
        use: <A, E>(watched: Watched, use: (opened: Effect.Success<ReturnType<typeof InterfaceMap.open>>) => Effect.Effect<A, E>) => acquire(watched).pipe(Effect.flatMap(use), Effect.scoped),
        read: Effect.fnUntraced(
            function* (bundle: string) {
                const rows = yield* Table.select(applications, { bundle: [bundle] });
                return Record.fromEntries(
                    yield* Effect.forEach(
                        rows,
                        Effect.fnUntraced(function* ({ language }: { readonly language: string }) {
                            const opened = yield* RcMap.getOption(maps, { identifier: bundle, language });
                            const map = yield* Option.match(opened, { onNone: () => InterfaceMap.read(bundle, language), onSome: (held) => held.present });
                            return [language, map] as const;
                        }),
                    ),
                );
            },
            Effect.scoped,
            Effect.provideContext(stored),
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceMap };
