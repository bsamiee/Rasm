import { Report } from '@rasm/agent-report';
import { Host } from '@rasm/darwin/host';
import type { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { Server } from '@rasm/mcp/server';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Equal, Function, HashMap, HashSet, Match, Option, Order, Predicate, Record, Result, String, Struct, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { InterfaceIndex } from '#/interface-index';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type ReportRow = Report['rows'][number];
type Container = typeof Element.cases.container.Type;
type Node = ReturnType<typeof InterfaceIndex.recall>[number];
type NounKey = Container['kind'] | 'control' | 'option' | 'item' | 'row' | 'character' | 'popUp' | 'match';
interface Marks {
    readonly read: InterfaceIndex;
    readonly changed: HashSet.HashSet<typeof Element.Ref.Type>;
    readonly gone: ReadonlyMap<typeof Element.Ref.Type, readonly string[]>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUTS = ['text', 'options', 'rows', 'containers'] as const;
const KEPT = { options: 6, words: 6, showing: 8 } as const;
const WORDS = new Intl.Segmenter(undefined, { granularity: 'word' });
const NAMING = /[\p{L}\p{N}]/u;
const SAY = { gone: 'not shown', front: 'front' } as const;
const SPECIAL: Readonly<Partial<Record<NounKey, string>>> = { web: 'web view', popUp: 'pop-up' };
const MEMORY_PRESSURE: Readonly<Partial<Record<Effect.Success<Host['Service']['pressure']>['memory']['pressure'], string>>> = { DISPATCH_MEMORYPRESSURE_WARN: 'warning', DISPATCH_MEMORYPRESSURE_CRITICAL: 'critical' };
const THERMAL_PRESSURE: Readonly<Partial<Record<Effect.Success<Host['Service']['pressure']>['thermal'], string>>> = { kOSThermalPressureLevelHeavy: 'heavy', kOSThermalPressureLevelTrapping: 'trapping', kOSThermalPressureLevelSleeping: 'sleeping' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const noun = (key: NounKey) => {
    const one = SPECIAL[key] ?? String.noCase()(key);
    return { one, other: one.endsWith('ch') ? `${one}es` : `${one}s` } as const;
};
const inspect = (given: Tool.ParametersEncoded<typeof Tools.inspect>) => (after: Option.Option<string>) => Report.toolCall(Tools.inspect, Option.match(after, { onNone: () => given, onSome: (at) => ({ ...given, after: at }) }));
const label = (held: Readonly<Record<string, string | number | boolean | undefined>>) =>
    Record.collect(
        Record.filter(held, (value): value is string | number | true => value !== undefined && value !== false && value !== ''),
        (key, value) => (value === true ? String.noCase()(key) : `${String.noCase()(key)}: ${Predicate.isNumber(value) ? Report.format.count(value) : value}`),
    );
const shortcut = ({ key, modifiers }: typeof Element.Shortcut.Type) => [...modifiers.map(String.capitalize), key].join('-');
const help = (text: string | undefined, name: string | undefined, whole: boolean) => (text !== undefined && text !== name && (whole || name === undefined || !NAMING.test(name)) ? Report.quoted(text) : undefined);
const caption = (kind: Container['kind'], ref?: typeof Element.Ref.Type, title?: string) => [...Array.fromNullishOr(ref).map((at) => InterfaceIndex.refer(kind, at)), noun(kind).one, ...Array.fromNullishOr(title).filter(String.isNonEmpty).map(Report.quoted)];
const classify = (element: Node['element']): readonly string[] =>
    Match.value(element).pipe(
        Match.tag('container', ({ kind }) => [noun(kind).one]),
        Match.tag('control', ({ kind }) => (kind === 'action' || kind === 'item' || kind === 'label' ? [] : [kind])),
        Match.orElse(({ _tag }) => [_tag]),
    );
const link = (read: InterfaceIndex, ref: typeof Element.Ref.Type | undefined) =>
    Option.fromUndefinedOr(ref).pipe(
        Option.flatMap((at) => InterfaceIndex.get(read, at)),
        Option.flatMap(({ token }) => token),
        Option.getOrUndefined,
    );
const shows = (read: InterfaceIndex, ref: typeof Element.Ref.Type) => Option.exists(InterfaceIndex.get(read, ref), ({ element }) => element.ref === ref);
const members = Function.memoize((read: InterfaceIndex) => Map.groupBy(InterfaceIndex.list(read), ({ containers }) => Array.lastNonEmpty(containers).ref));
const scroll = ({ vertical = 0, horizontal = 0, rows, showing }: NonNullable<Result.Result.Success<(typeof Action.Outcome.Type)['outcomes'][number]>['scrolled']>, wheel: boolean): readonly string[] => {
    const moved = Record.collect(
        Record.filter({ down: vertical, across: horizontal }, (at) => at !== 0),
        (way, at) => `scrolled ${Report.format.percent(at)} ${way}`,
    );
    const listed = Array.match(showing, {
        onEmpty: Array.empty<string>,
        onNonEmpty: (held) => {
            const span = [`rows ${Array.headNonEmpty(held).index + 1} to ${Array.lastNonEmpty(held).index + 1}`, ...Array.fromNullishOr(rows).map((total) => `of ${total}`)].join(' ');
            const [named, rest] = Array.splitAt(held, KEPT.showing);
            const labels = [...named.map(({ index, label: text }) => UndefinedOr.match(text, { onUndefined: () => `row ${index + 1}`, onDefined: Report.quoted })), ...(Array.isReadonlyArrayEmpty(rest) ? [] : [Report.format.count(rest.length, { other: 'more' })])];
            return [`${span}: ${labels.join(', ')}`];
        },
    });
    return wheel ? [...moved, ...listed] : moved.map((fact) => `${fact} first`);
};
const nest = (marks: Marks, within: Option.Option<Container>, children: readonly Element[], chosen?: string) => {
    const named = new Set([...Option.toArray(within).flatMap(({ title }) => Array.fromNullishOr(title)), ...children.flatMap((child) => (child._tag === 'control' && child.kind !== 'label' ? Array.fromNullishOr(child.label?.text) : []))]);
    const [bare, shown] = Array.partition(
        children.filter((child) => !(child._tag === 'control' && (Option.exists(within, ({ windowButtons = [] }) => windowButtons.includes(child.ref)) || (child.kind === 'label' && Predicate.isTagged(child.value, 'text') && named.has(child.value.value))))),
        (child) => (child._tag === 'control' && child.enabled === false && child.label === undefined && child.value === undefined && Array.isReadonlyArrayEmpty(child.children) ? Result.succeed(child) : Result.fail(child)),
    );
    const rows = shown.map(draw(marks, within, false, chosen));
    const common = rows.length > 1 ? Array.drop(rows, 1).reduce((kept, { facts = [] }) => kept.intersection(new Set(facts)), new Set(rows[0]?.facts)) : new Set<string>();
    const groupNoun = noun(
        Option.getOrElse(
            Array.findFirst(['option', 'row', 'item'] as const, (kind) => shown.every((child) => (child._tag === 'option' ? child._tag : child.kind) === kind)),
            () => 'control' as const,
        ),
    ).other;
    return {
        facts: [...Array.fromIterable(common).map((fact) => `all ${groupNoun} ${fact}`), ...(Array.isReadonlyArrayEmpty(bare) ? [] : [`${Report.format.count(bare.length)} unnamed disabled`])],
        rows: rows.map((each) => ({ ...each, facts: (each.facts ?? []).filter((fact) => !common.has(fact)) })),
    };
};
const runRows = (kind: Parameters<typeof InterfaceIndex.formatValue>[0], runs: Container['runs']): readonly ReportRow[] => {
    const print = InterfaceIndex.formatValue(kind);
    return (runs ?? []).map(({ range, text, attributes }) => ({ head: [], value: print(text), facts: [...label({ range: print({ _tag: 'range', ...range }) }), ...Record.collect(attributes, (key, value) => `${key}: ${print(value)}`)] }));
};
const container = (marks: Marks, held: Container): ReportRow => {
    const { read, gone } = marks;
    const token = InterfaceIndex.refer(held.kind, held.ref);
    const listing = inspect({ in: token });
    const said = new Set((members(read).get(held.ref) ?? []).flatMap(({ name, value }) => [...Option.toArray(name), ...Option.toArray(value)]));
    const below = nest(marks, Option.some(held), held.children);
    const rows: readonly ReportRow[] = [
        ...below.rows,
        ...(held.runs === undefined ? held.text.filter((text) => !said.has(text) && !said.has(InterfaceIndex.formatValue('text')(text))).map((text) => ({ head: [], value: InterfaceIndex.formatValue('text')(text), cut: CUTS.indexOf('text') })) : runRows('text', held.runs)),
        ...Array.fromNullishOr(gone.get(held.ref))
            .filter(Array.isReadonlyArrayNonEmpty)
            .map((tokens) => ({ head: ['gone'], value: tokens.join(', ') })),
    ];
    return {
        head: caption(held.kind, held.ref, held.title),
        facts: [
            ...label({
                ...Struct.pick(held, ['focused', 'modal', 'prompting', 'edited', 'fullScreen', 'minimized', 'closed']),
                loading: held.loaded === false,
                loaded: UndefinedOr.map(held.loadingProgress, (done) => (done < 1 ? Report.format.percent(done) : undefined)),
                close: link(read, held.close),
                document: held.document,
                help: help(held.help, held.title, false),
            }),
            ...below.facts,
            ...Record.collect(
                Record.filter({ opaque: Report.toolCall(Tools.view, { of: token }), truncated: listing(Option.none()) }, (_, key) => held[key]),
                (key, call) => `${key} - ${call.format()}`,
            ),
        ],
        pinned: held.prompting || rows.some(({ pinned }) => pinned === true),
        rows,
        more: listing,
    };
};
const control = (marks: Marks, within: Option.Option<Container>, held: typeof Element.cases.control.Type, whole: boolean): ReportRow => {
    const { read, changed } = marks;
    const [token, print] = [InterfaceIndex.refer(held.kind, held.ref), InterfaceIndex.formatValue(held.kind)];
    const source = held.label?.source;
    const text = Predicate.isTagged(held.value, 'text') ? held.value.value : undefined;
    const [cells, listed]: readonly [readonly Element[], readonly Element[]] = held.kind === 'row' ? [held.children, []] : [[], held.children];
    const below = nest(marks, within, listed, text);
    const name = Option.filter(
        Option.flatMap(InterfaceIndex.get(read, held.ref), ({ name: stated }) => stated),
        () => !cells.some((cell) => cell._tag === 'control' && cell.label?.text === held.label?.text),
    );
    const inline = cells.flatMap((cell) => {
        const { head, value } = draw(marks, within)(cell);
        const stated = cell._tag === 'control' && cell.label?.source === 'roleDescription' ? Option.fromUndefinedOr(cell.value) : Option.none();
        return Option.match(stated, {
            onNone: () => [[head.join(' '), ...Array.fromNullishOr(value)].join(': ')],
            onSome: (entry) => (Predicate.isTagged(entry, 'text') && Option.contains(name, entry.value) ? [] : [[...(cell._tag === 'control' ? Array.fromNullishOr(cell.column) : []), ...Array.fromNullishOr(value)].join(': ')]),
        });
    });
    const joins = (stated: string) => {
        const group = Option.filter(within, () => held.group === true && held.value === undefined);
        const names = Option.toArray(group).flatMap((scope) => [...(members(read).get(scope.ref) ?? []).flatMap((each) => Option.toArray(each.name)), ...scope.text]);
        const parts = names.filter((part) => part.length < stated.length && stated.includes(part)).toSorted((left, right) => right.length - left.length);
        return parts.length > 1 && !NAMING.test(parts.reduce((rest, part) => rest.replaceAll(part, ' '), stated));
    };
    const naming = Option.exists(name, joins) ? ['group'] : Option.toArray(Option.map(name, Report.quoted));
    const valueEntry = Option.filter(Option.fromUndefinedOr(held.value), () => Array.isReadonlyArrayEmpty(inline) && source !== 'value' && held.kind !== 'label');
    const role = { default: Option.exists(within, (scope) => scope.default === held.ref), cancel: Option.exists(within, (scope) => scope.cancel === held.ref), focused: held.focused, changed: HashSet.has(changed, held.ref) };
    const kept = held.kind === 'collection' ? { cut: CUTS.indexOf('rows'), through: Tools.rows - 1 } : { cut: CUTS.indexOf('options'), through: listed.findIndex((child) => child._tag === 'option' && child.label === text) + KEPT.options };
    const rows = [...runRows(held.kind, held.runs), ...below.rows.map((each, at) => (at > kept.through ? { ...each, cut: kept.cut } : each))];
    return {
        head: [token, ...classify(held), ...[[...naming, ...inline].join(', ')].filter(String.isNonEmpty)],
        ...Option.getOrUndefined(Option.map(valueEntry, (stated) => ({ value: print(stated) }))),
        facts: [
            ...label({
                disabled: held.enabled === false,
                ...role,
                selected: held.selected === 'marked' ? held.selected : held.kind === 'row' && held.selected !== undefined,
                mark: UndefinedOr.map(held.mark, Report.quoted),
                opens: link(read, held.opens),
                'opens popup': held.popup ?? held.opensPopup,
                'alternate of': link(read, held.alternate),
                separated: held.separated,
                ...(whole ? held.range : UndefinedOr.map(held.range, (range) => Struct.pick(range, ['minimum', 'maximum']))),
                shortcut: UndefinedOr.map(held.shortcut, shortcut),
                placeholder: String.isNonEmpty(text ?? '') ? undefined : UndefinedOr.map(held.placeholder, Report.quoted),
                level: held.level === 0 ? undefined : held.level,
                expanded: held.expanded,
                collapsed: held.expanded === false,
                rows: held.total,
                columns: Array.dedupe(
                    Array.fromNullishOr(listed.find((child) => child._tag === 'control' && child.kind === 'row'))
                        .flatMap((row) => [row, ...row.children])
                        .flatMap((each) => (each._tag === 'control' ? Array.fromNullishOr(each.column) : [])),
                )
                    .map(Report.quoted)
                    .join(', '),
                sort: held.sort,
                column: UndefinedOr.map(held.column, Report.quoted),
                selectedTextRanges: (held.selectedTextRanges ?? [])
                    .filter(({ length }) => whole || length > 0)
                    .map((range) => print({ _tag: 'range', ...range }))
                    .join(', '),
                numberOfCharacters: held.numberOfCharacters === text?.length ? undefined : held.numberOfCharacters,
                invalid: held.invalid,
                required: held.required,
                current: held.current,
                help: help(held.help, source === 'roleDescription' ? undefined : held.label?.text, whole),
                ...(whole
                    ? {
                          actions: UndefinedOr.map(held.actions, Report.format.list),
                          frame: UndefinedOr.map(held.frame, (value) => print({ _tag: 'rect', value })),
                          contentSize: UndefinedOr.map(held.scroll?.contentSize, (value) => print({ _tag: 'size', value })),
                          insertionPointLineNumber: held.insertionPointLineNumber,
                          labels: UndefinedOr.map(held.labels, Report.format.list),
                          alternateUIVisible: held.alternateUIVisible,
                      }
                    : {}),
            }),
            ...Array.fromNullishOr(held.scroll).flatMap(({ verticalScrollBar = 0, horizontalScrollBar = 0 }) => scroll({ vertical: verticalScrollBar, horizontal: horizontalScrollBar, showing: [] }, true)),
            ...below.facts,
        ],
        pinned: Record.some({ ...role, selected: held.selected !== undefined, answer: held.kind === 'action' && Option.exists(within, (scope) => scope.prompting), below: rows.some(({ pinned }) => pinned === true) }, (on) => on === true),
        ...(Array.isReadonlyArrayEmpty(rows) ? {} : { rows, more: inspect({ in: token }) }),
        ...(held.kind === 'label' ? { cut: CUTS.indexOf('text') } : {}),
    };
};
const draw =
    (marks: Marks, within: Option.Option<Container>, whole = false, chosen?: string) =>
    (element: Element): ReportRow =>
        Element.match(element, {
            container: (held) => container(marks, held),
            control: (held) => control(marks, within, held, whole),
            option: (held) => ({
                head: [InterfaceIndex.refer(held._tag, held.ref), Report.quoted(held.label)],
                facts: label({ selected: chosen === held.label, shortcut: UndefinedOr.map(held.shortcut, shortcut), help: help(held.help, held.label, whole) }),
                pinned: chosen === held.label,
            }),
        });
const survey = (marks: Marks): readonly ReportRow[] => {
    const { read } = marks;
    const tops = (flag: 'prompting' | 'focused') => new Set(InterfaceIndex.list(read).flatMap(({ element, containers }) => (element._tag === 'container' && element[flag] === true ? [Array.headNonEmpty(containers).ref] : [])));
    const [prompting, focused] = [tops('prompting'), tops('focused')];
    const ordered = Array.sortWith(read.tree.elements, ({ ref }) => [prompting.has(ref), focused.has(ref)] as const, Order.flip(Order.Tuple([Order.Boolean, Order.Boolean])));
    const primary = Option.getOrElse(
        Array.findFirst([prompting, focused], (held) => held.size > 0),
        () => new Set(Array.take(ordered, 1).map(({ ref }) => ref)),
    );
    return ordered.map((element) => {
        const line = draw(marks, Option.none())(element);
        return primary.has(element.ref) ? line : { ...line, rows: (line.rows ?? []).map((row) => ({ ...row, cut: CUTS.indexOf('containers') })) };
    });
};
const mention =
    (read: InterfaceIndex, gone = true) =>
    (node: Node): ReportRow => {
        const build = Array.head(read.map.application.builds);
        const at = (locator: Option.Option<string>) =>
            locator.pipe(
                Option.flatMap((held) => Array.head(InterfaceIndex.locate(read, held))),
                Option.flatMap(({ token }) => token),
                Option.getOrUndefined,
            );
        const when = Element.Condition.match({
            value: ({ at: locator, value }) => Array.take(InterfaceIndex.locate(read, locator), 1).flatMap(({ name, element }) => (element._tag === 'control' && Option.isSome(name) ? [`when ${name.value} is ${InterfaceIndex.formatValue(element.kind)(value)}`] : [])),
            documents: ({ held }) => [held ? 'when a document is open' : 'when no document is open'],
            modal: ({ at: locator }) => (locator === null ? ['when no dialog is open'] : Array.take(InterfaceIndex.locate(read, locator), 1).flatMap(({ name }) => Option.toArray(name).map((title) => `when ${title} is open`))),
        });
        const facts = Match.value(node).pipe(
            Match.when({ live: true }, Array.empty<string>),
            Match.when({ element: { _tag: 'container' } }, ({ element }) => label({ [SAY.gone]: true, build: Option.isNone(build) || Equal.equals(build, element.stats.verified) ? undefined : Option.getOrElse(element.stats.verified, () => 'unversioned'), modal: element.modal })),
            Match.when({ element: { _tag: 'control' } }, ({ element, value }) => [
                ...label({
                    [SAY.gone]: gone,
                    'last value': Option.getOrUndefined(value),
                    mark: Option.getOrUndefined(Option.map(element.mark, Report.quoted)),
                    opens: at(element.opens),
                    'alternate of': at(element.alternate),
                    separated: Option.getOrUndefined(element.separated),
                    shortcut: Option.getOrUndefined(Option.map(element.shortcut, shortcut)),
                }),
                ...Option.match(element.presence, { onNone: Array.empty, onSome: ({ with: seen, against }) => seen.filter((atom) => against.some((other) => other._tag === atom._tag && (atom._tag !== 'value' || (other._tag === 'value' && other.at === atom.at)) && !Equal.equals(other, atom))) }).flatMap(when),
            ]),
            Match.orElse(Array.empty<string>),
        );
        return {
            head: [...Option.toArray(Option.firstSomeOf(node.live ? [node.token] : [node.token, node.path])), ...classify(node.element), ...(node.live ? Option.toArray(Option.map(node.path, Report.quoted)) : [])],
            facts,
            ...(node.live ? Option.getOrUndefined(Option.map(node.value, (value) => ({ value }))) : {}),
        };
    };
const page = (held: ReportRow, after: Option.Option<Node>): Result.Result<readonly ReportRow[], Unmatched> => {
    const rows = held.rows ?? [];
    const start: Result.Result<number, Unmatched> = Option.match(
        Option.flatMap(after, ({ token }) => token),
        {
            onNone: () => Result.succeed(0),
            onSome: (token) =>
                Option.match(
                    Array.findFirstIndex(rows, ({ head }) => Option.contains(Array.head(head), token)),
                    {
                        onNone: () => Result.fail(Unmatched.of({ subject: ['item', ...Array.fromNullishOr(held.more).map((more) => `of ${more(Option.none()).format()}`)].join(' '), query: Option.some(token), candidates: rows.flatMap(({ head }) => Array.take(head, 1)) })),
                        onSome: (found) => Result.succeed(found + 1),
                    },
                ),
        },
    );
    return Result.map(start, (from) => [{ ...held, rows: Array.drop(rows, from).map((each) => Struct.omit(each, ['cut'])) }]);
};
const render = (read: InterfaceIndex, { in: within = Option.none(), after = Option.none(), changed = HashSet.empty() }: { readonly in?: Option.Option<Node>; readonly after?: Option.Option<Node>; readonly changed?: HashSet.HashSet<typeof Element.Ref.Type> } = {}): Result.Result<readonly ReportRow[], Unmatched> => {
    const marks: Marks = { read, changed, gone: new Map() };
    const held: Result.Result<ReportRow, Unmatched> = Option.match(within, {
        onNone: () => Result.succeed({ head: [], rows: survey(marks), more: inspect({}) }),
        onSome: (node) =>
            node.live
                ? Option.match(InterfaceIndex.get(read, node.element.ref), {
                      onNone: () => Result.fail(Unmatched.of({ subject: 'container or control of this read', query: node.token, candidates: InterfaceIndex.list(read).flatMap(({ element, token }) => (element._tag === 'container' ? Option.toArray(token) : [])) })),
                      onSome: (found) => Result.succeed(draw(marks, Option.some(Array.lastNonEmpty(found.containers)), true)(found.element)),
                  })
                : Result.succeed({
                      ...mention(read)(node),
                      ...Option.getOrUndefined(
                          Option.map(
                              Option.filter(node.token, () => node.element._tag === 'container'),
                              (token) => ({ rows: InterfaceIndex.recall(read, node.element.locator).map(mention(read, false)), more: inspect({ in: token }) }),
                          ),
                      ),
                  }),
    });
    return Result.flatMap(held, (line) => page(line, after));
};
const hits = (read: InterfaceIndex, found: readonly Node[], given: Tool.ParametersEncoded<typeof Tools.inspect>, after: Option.Option<Node> = Option.none()): Result.Result<readonly ReportRow[], Unmatched> => {
    const rows = found.map((node) => {
        const line = mention(read)(node);
        const openers = Result.match(InterfaceIndex.open(read, node), { onFailure: Array.empty<string>, onSuccess: (chain) => chain.flatMap(({ token }) => Option.toArray(token)) });
        return { ...line, facts: [...(line.facts ?? []), ...label({ 'opened by': openers.join(', ') })] };
    });
    return page({ head: [], rows, more: inspect(given) }, after);
};
const changes = (before: InterfaceIndex, after: InterfaceIndex, touched: ReadonlySet<typeof Element.Ref.Type>): readonly ReportRow[] => {
    const steady = (element: Element): readonly (typeof Element.Ref.Type)[] => element.children.flatMap((child) => (child._tag === 'container' || (child._tag === 'control' && child.kind === 'row') ? [] : [child.ref, ...steady(child)]));
    const own = (read: InterfaceIndex, ref: typeof Element.Ref.Type) => new Set(Option.match(InterfaceIndex.get(read, ref), { onNone: Array.empty<typeof Element.Ref.Type>, onSome: ({ element }) => steady(element) }));
    const fields = ['value', 'selected', 'expanded'] as const;
    const changed = HashSet.fromIterable(
        InterfaceIndex.list(after).flatMap(({ element }) =>
            element._tag === 'control' && touched.has(element.ref) && Option.exists(InterfaceIndex.get(before, element.ref), (prior) => prior.element._tag === 'control' && !Equal.equals(Struct.pick(prior.element, fields), Struct.pick(element, fields))) ? [element.ref] : [],
        ),
    );
    const keep = (element: Element): readonly Element[] => {
        const whole = element._tag === 'container' && !(shows(before, element.ref) && own(before, element.ref).symmetricDifference(own(after, element.ref)).size === 0);
        const children = element.children.flatMap((child) => (whole && child._tag !== 'container' ? [child] : keep(child)));
        const pruned = element._tag === 'container' && !whole ? { ...element, children, text: [], truncated: false } : { ...element, children };
        return whole || HashSet.has(changed, element.ref) || Array.isReadonlyArrayNonEmpty(children) ? [pruned] : [];
    };
    const gone = new Map(
        members(before)
            .entries()
            .map(([ref, nodes]) => [ref, nodes.flatMap(({ element, token }) => (element._tag === 'container' || shows(after, element.ref) ? [] : Option.toArray(token)))] as const),
    );
    const closed: readonly ReportRow[] = InterfaceIndex.list(before).flatMap(({ element, name }) =>
        element._tag === 'container' && !shows(after, element.ref)
            ? [
                  {
                      head: caption(element.kind, element.ref, Option.getOrUndefined(name)),
                      facts: [
                          'closed',
                          ...Option.getOrElse(
                              Option.flatMap(HashMap.get(after.unvisited, element.ref), ({ gone: facts }) => facts),
                              Array.empty<string>,
                          ),
                      ],
                  },
              ]
            : [],
    );
    return [...after.tree.elements.flatMap(keep).map(draw({ read: after, changed, gone }, Option.none())), ...closed];
};
const clipboard = (instance: Instance['instance'], { locator, types, accessBehavior, detectedPatterns, contentType, content }: typeof Action.Pasteboard.Type, asked: boolean) => {
    const text = content?._tag === 'text' ? content.value : undefined;
    const shown = UndefinedOr.map(text, (value) => {
        const words = Iterator.from(WORDS.segment(value)).filter(({ isWordLike }) => isWordLike === true);
        const end = asked
            ? value.length
            : (words
                  .drop(KEPT.words - 1)
                  .map(({ index, segment }) => index + segment.length)
                  .next().value ?? value.length);
        return value.slice(0, Math.min(Report.page, end)).toWellFormed();
    });
    const facts = [
        ...(text === undefined || text.length === shown?.length ? [] : [Report.format.count(text.length, noun('character'))]),
        ...label({
            empty: Array.isReadonlyArrayEmpty(types),
            content: content === undefined || content._tag === 'text' ? undefined : content._tag,
            types: asked && Report.format.list(types),
            detectedPatterns: asked && Report.format.list(detectedPatterns),
            contentType,
        }),
        ...(content?._tag === 'withheld' ? [`Paste from Other Apps ${accessBehavior} in System Settings > Privacy & Security`] : []),
    ];
    return AutomationClient.use((server) => server.intern({ instance, locators: [locator] })).pipe(Effect.map(Array.map((ref) => ({ head: [InterfaceIndex.refer('clipboard', ref), 'clipboard'], facts, ...(shown === undefined ? {} : { value: InterfaceIndex.formatValue('text')(shown) }) }))));
};
const subject = Effect.fnUntraced(function* (name: string, { instance, state }: Pick<Instance, 'instance' | 'state'>, { verb, facts = [], troubled = false, keyed = false }: { readonly verb?: string; readonly facts?: readonly string[]; readonly troubled?: boolean; readonly keyed?: boolean } = {}) {
    const [{ session }, handle] = yield* Effect.all([AutomationClient, Server.Handle]);
    const [screen, target] = yield* Effect.all([session, handle.get(Target)]);
    const stalled = Instance.State.match(state, {
        running: ({ status }) => Instance.State.Status.matchOrElse(status, { responding: Array.empty<string> }, (standing) => [standing._tag, ...Instance.State.Status.facts(standing)]),
        failed: ({ failure }) => [failure.message],
        exited: ({ _tag }) => [_tag],
    });
    const host = troubled || Array.isReadonlyArrayNonEmpty(stalled) ? Option.getOrUndefined(yield* Effect.serviceOption(Host)) : undefined;
    const strain = host === undefined ? Option.none() : yield* Effect.option(Effect.tapError(host.pressure, (error) => Effect.logWarning('host pressure read failed', error)));
    const departures = [
        ...stalled,
        ...label({ [SAY.front]: state._tag === 'running' && state.active }),
        ...Option.match(screen, { onNone: Array.empty<string>, onSome: ({ onConsole, locked, asleep, secureInput }) => label({ 'screen in another session': !onConsole, 'screen locked': locked, 'display asleep': asleep, 'secure input on': keyed && secureInput }) }),
        ...Option.match(strain, {
            onNone: Array.empty<string>,
            onSome: ({ memory, thermal, advisory, lowPowerMode }) =>
                label({
                    'memory pressure': MEMORY_PRESSURE[memory.pressure],
                    'thermal pressure': THERMAL_PRESSURE[thermal],
                    'system load advisory': Record.some(advisory, (level) => level === 'kIOSystemLoadAdvisoryLevelBad') && 'bad',
                    'low power mode': lowPowerMode,
                }),
        }),
        ...facts,
    ];
    return verb !== undefined || Array.isReadonlyArrayNonEmpty(departures) || !target.targets(instance) ? [{ head: [name, ...Array.fromNullishOr(verb)], facts: departures, pinned: true }] : [];
});
const Outline = { subject, caption, render, hits, changes, clipboard, scroll, shortcut, noun, say: SAY } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Outline };
