import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import type { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import type { Handle } from '@rasm/mcp/handle';
import { Array, type Duration, Effect, Function, HashMap, Match, Option, Predicate, Queue, Record, Ref, Result, Schema, type Scope, Stream, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import type { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type InspectParameters = Tool.Parameters<(typeof AutomationTools)['tools']['inspect']>;
type Node = Parameters<InterfaceOutline['openers']>[0];
interface ReadAfterEvent {
    readonly read: InterfaceOutline;
    readonly event: Option.Option<InstanceEvent>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sameElements = Schema.toEquivalence(InterfaceTree.mapFields(Struct.omit(['sequence'])));
const sameState = Option.makeEquivalence(Schema.toEquivalence(Instance.State));

const inspectPoint = Effect.fnUntraced(function* (target: ApplicationInterface, { in: within, space }: InspectParameters, point: typeof InterfaceElement.Point.Type) {
    const client = yield* AutomationClient;
    const { instance, state } = target.watched;
    const toScreenPoint = yield* target.screenPointOf({ state, within, space });
    const { at, window } = yield* Effect.fromResult(toScreenPoint(point));
    const windowField = window.pipe(Option.bindTo('window'), Option.getOrUndefined);
    const { matches, ...result } = yield* client.query({ instance, query: { root: { _tag: 'point', at, ...windowField }, attributes: ['AXRole', 'AXSubrole', 'AXIdentifier', 'AXTitle', 'AXDescription', 'AXHelp', 'AXPosition', 'AXSize', 'AXEnabled', 'AXFocused'] } });
    const hits = yield* Effect.forEach(matches, (match) =>
        client.actions({ instance, ref: match.reference }).pipe(
            Effect.mapError(AutomationError.classify),
            Effect.result,
            Effect.map((actions) => ({ ...match, actions })),
        ),
    );
    return { hit: { ...result, at, ...windowField, matches: hits } };
});

// --- [WAITING]

const isShown = ({ tree }: InterfaceOutline) => tree.sequence > 0 || tree.elements.some((element) => element._tag === 'container' && !InterfaceOutline.Kinds.isMenu(element.kind));
const awaitChange = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, bound: Duration.Duration) {
    const client = yield* AutomationClient;
    const { instance } = target.watched;
    const read = (event: ReadAfterEvent['event']) => Effect.map(target.read(), (outline): ReadAfterEvent => ({ read: outline, event }));
    const attempt = (event: ReadAfterEvent['event']) =>
        read(event).pipe(
            Effect.asSome,
            Effect.catchIf(AutomationError.hasReason('unanswered', 'unresponsive', 'circuitOpen'), () => Effect.succeedNone),
        );
    const wakes = yield* Queue.unbounded<ReadAfterEvent['event']>();
    yield* Stream.merge(
        client.events.pipe(
            Stream.filter((event) => event.instance === instance && event.change._tag !== 'started'),
            Stream.map(Option.some),
        ),
        client.follow(instance).pipe(
            Stream.map(Option.map(Struct.get('state'))),
            Stream.changesWith(sameState),
            Stream.drop(1),
            Stream.map(() => Option.none<InstanceEvent>()),
        ),
    ).pipe(
        Stream.runForEach((wake) => Queue.offer(wakes, wake)),
        Effect.forkScoped({ startImmediately: true }),
    );
    const first = yield* attempt(Option.none());
    const latest = yield* Ref.make(first);
    const isRead = ({ sequence }: InstanceEvent) => Option.exists(first, (settled) => sequence <= settled.read.sequence);
    const isChanged = ({ read: outline }: ReadAfterEvent) => Option.match(before, { onNone: () => isShown(outline), onSome: (prior) => outline.sequence > prior.sequence && !sameElements(outline.tree, prior.tree) });
    const settled = yield* Stream.fromQueue(wakes).pipe(
        Stream.filter((wake) => !Option.exists(wake, isRead)),
        Stream.mapEffect(attempt),
        Stream.filterMap(Result.fromOption(Function.constVoid)),
        Stream.tap((answered) => Ref.set(latest, Option.some({ ...answered, event: Option.none() }))),
        Stream.prepend(Option.toArray(first)),
        Stream.filter(isChanged),
        Stream.runHead,
        Effect.timeoutOption(bound),
    );
    const last = yield* Ref.get(latest);
    return yield* Option.match(Option.firstSomeOf([Option.flatten(settled), last]), { onSome: Effect.succeed, onNone: () => read(Option.none()) });
});

// --- [SCOPES]

const scopeOf = (node: Node, page: Pick<typeof InterfaceTree.Scope.cases.rows.Type, 'from' | 'count'>) =>
    Match.value(node).pipe(
        Match.withReturnType<Option.Option<typeof InterfaceTree.Scope.Type>>(),
        Match.when({ live: true, element: { _tag: 'control', kind: 'collection' } }, ({ element: { ref } }) => Option.some({ _tag: 'rows', ref, ...page })),
        Match.when({ live: true, element: { _tag: 'control', kind: 'text' } }, ({ element: { ref } }) => Option.some({ _tag: 'text', ref })),
        Match.when(InterfaceOutline.isMenuOpener, ({ element: { ref } }) => Option.some({ _tag: 'menu', ref })),
        Match.when({ live: true }, ({ containers }) => Option.some({ _tag: 'container', ref: Array.lastNonEmpty(containers).ref })),
        Match.orElse(() => Option.none()),
    );
const isClosedOpener = (read: InterfaceOutline, node: Node) => node.live && node.element._tag === 'control' && node.element.opens !== undefined && !read.isOpen(node.element.opens);

const readCurrent = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, { in: within, from = 0, wait }: InspectParameters) {
    const { rows } = yield* AutomationTools.Limits;
    const known = Option.gen(function* () {
        const outline = yield* wait === undefined ? before : Option.none();
        const node = yield* Option.flatMap(Option.fromUndefinedOr(within), (at) => Result.getSuccess(outline.resolve(at)));
        const reading = yield* node.live && !isClosedOpener(outline, node) ? scopeOf(node, { from, count: rows }) : Option.none();
        return { node, reading };
    });
    const answered = yield* known.pipe(
        Option.map(({ node, reading }) =>
            target.read(reading).pipe(
                Effect.map((read) => (Array.isReadonlyArrayNonEmpty(read.tree.elements) ? Option.some({ read, event: Option.none<InstanceEvent>(), subject: Option.some(node), menu: Option.none<Node>(), reading: Option.some(reading), scopedOutline: Option.some(read) }) : Option.none())),
                Effect.catchIf(AutomationError.hasReason('notOpen', 'absent'), () => Effect.succeedNone),
            ),
        ),
        Effect.transposeOption,
    );
    return Option.flatten(answered);
});
const readWhole = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, { in: within, from = 0, wait }: InspectParameters) {
    const { rows } = yield* AutomationTools.Limits;
    const { read: settled, event } = yield* wait === undefined ? Effect.map(target.read(), (read): ReadAfterEvent => ({ read, event: Option.none() })) : awaitChange(target, before, wait);
    const read = yield* Predicate.isString(within) ? target.expand(settled, within) : Effect.succeed(settled);
    const subject = yield* Option.fromUndefinedOr(within).pipe(
        Result.transposeMapOption((at) => read.resolve(at)),
        Effect.fromResult,
    );
    const menu = Option.gen(function* () {
        const node = yield* Option.filter(subject, (each) => isClosedOpener(read, each));
        const { locator } = yield* 'locator' in node.element ? read.map.menu(node.element.locator) : Option.none();
        return yield* Array.findFirst(read.locate(locator), ({ live }) => !live);
    });
    const reading = Option.isNone(menu) ? Option.flatMap(subject, (node) => scopeOf(node, { from, count: rows })) : Option.none();
    const scopedOutline = yield* reading.pipe(
        Option.map((scope) => target.read(scope)),
        Effect.transposeOption,
    );
    return { read, event, subject, menu, reading, scopedOutline };
});

// --- [RESULTS]

const remember = Effect.fnUntraced(function* (target: ApplicationInterface, read: InterfaceOutline, nodes: readonly Extract<Node, { readonly live: false }>[]) {
    const refs = yield* target.intern(Array.dedupe(nodes.map(({ element: { locator } }) => locator)));
    const items = yield* Effect.forEach(nodes, ({ above, name, path, containers: [owner], element }) =>
        Effect.map(
            Effect.fromOption(HashMap.get(refs, element.locator), () =>
                AutomationToolsError.of(
                    { _tag: 'NotInterned' },
                    Option.getOrElse(path, () => element.kind),
                ),
            ),
            (ref) => {
                const label = Array.drop([...above, ...Option.toArray(name)], owner.trail.length);
                const within = Option.firstSomeOf([Option.flatMap(Array.head(read.locate(owner.locator)), Struct.get('path')), Option.map(Option.liftPredicate(owner.trail, Array.isReadonlyArrayNonEmpty), Array.join(' > '))]);
                return { within: Option.getOrElse(within, () => owner.kind), item: { ref, kind: element.kind, ...(Array.isReadonlyArrayNonEmpty(label) && { label: label.join(' > ') }), ...(element.value !== undefined && { value: element.value }) } };
            },
        ),
    );
    return Array.groupBy(items, Struct.get('within'));
});

const inspectTree = Effect.fnUntraced(function* (target: ApplicationInterface, given: InspectParameters) {
    const { from = 0, find, kind, unopened = false } = given;
    const isSearch = find !== undefined || kind !== undefined || unopened;
    const before = yield* target.current();
    const { read, event, subject, menu, reading, scopedOutline } = yield* Effect.flatMap(readCurrent(target, before, given), Option.match({ onSome: Effect.succeed, onNone: () => readWhole(target, before, given) }));
    const shown = scopedOutline.pipe(
        Option.filter(({ tree }) => Array.isReadonlyArrayNonEmpty(tree.elements)),
        Option.getOrElse(() => read),
    );
    const opened = Option.exists(reading, ({ _tag }) => _tag === 'menu') ? Option.flatMap(scopedOutline, (outline) => Option.flatMap(Array.head(outline.tree.elements), ({ ref }) => outline.get(ref))) : Option.none();
    const focus = Option.firstSomeOf([menu, opened, subject]);
    const pages = yield* isSearch && Option.isNone(subject) && !unopened ? target.readRemainingRows() : Effect.succeed([]);
    const merged = Option.getOrElse(yield* target.current(), () => read);
    const descendants = (ref: typeof InterfaceElement.Ref.Type): readonly Node[] => Option.toArray(shown.get(ref)).flatMap((node) => [node, ...node.element.children.flatMap((child) => descendants(child.ref))]);
    const descendantNodes = Option.map(focus, (node) => (node.live ? Array.drop(descendants(node.element.ref), 1) : merged.recall(node.element.locator)));
    const searchedNodes = unopened ? Option.some(merged.map.unopened.flatMap(({ control }) => merged.locate(control))) : descendantNodes;
    const recalled = Option.match(focus, { onNone: Array.empty<Node>, onSome: (node) => (node.live ? [] : [node, ...merged.recall(node.element.locator)]) });
    const items = isSearch ? merged.find({ query: find, kind, among: Option.getOrUndefined(searchedNodes) }) : recalled;
    const [live, rememberedNodes] = Array.partition(items, (node) => (node.live ? Result.succeed(node.element) : Result.fail(node)));
    const remembered = yield* remember(target, merged, rememberedNodes);
    const root = Option.flatMap(focus, (node) => (node.live ? shown.get(node.element.ref) : Option.none()));
    const { cursor, tool } = read.tree.pointer ?? {};
    const cursorTools = cursor?._tag === 'custom' ? Option.toArray(read.map.toolsWithCursor(cursor.digest)).flatMap(Record.keys) : [];
    const next = Option.gen(function* () {
        const { ref, count } = yield* Option.filter(reading, InterfaceTree.Scope.isAnyOf(['rows']));
        const { element } = yield* shown.get(ref);
        const { total } = yield* Option.liftPredicate(element, InterfaceElement.isAnyOf(['control']));
        const listed = InterfaceOutline.rows(element);
        return yield* (total === undefined ? listed >= count : total > from + listed) ? Option.some({ in: ref, from: from + listed }) : Option.none();
    });
    return {
        ...(!isSearch && Array.isReadonlyArrayEmpty(recalled) && { tree: Option.match(root, { onNone: () => shown.tree, onSome: ({ element }) => ({ ...shown.tree, elements: [element] }) }) }),
        ...((Array.isReadonlyArrayNonEmpty(live) || (isSearch && Array.isReadonlyArrayEmpty(rememberedNodes))) && { items: live.map((element) => ({ ...element, children: [] })) }),
        ...(Array.isReadonlyArrayNonEmpty(rememberedNodes) && { remembered: Record.map(remembered, Array.map(Struct.get('item'))) }),
        ...next.pipe(Option.bindTo('next'), Option.getOrUndefined),
        ...event.pipe(Option.map(Struct.get('change')), Option.bindTo('event'), Option.getOrUndefined),
        partialCollections: pages.filter(({ total, read: rows }) => total > Result.getOrElse(rows, () => 0)).map(({ read: rows, ...page }) => ({ ...page, read: Result.mapError(rows, AutomationError.classify) })),
        cursorTools: cursorTools.filter((named) => named !== tool),
    };
});

const inspect = Effect.fnUntraced(function* (given: InspectParameters): Effect.fn.Return<Tool.Success<(typeof AutomationTools)['tools']['inspect']>, Error, AutomationClient | InterfaceMaps | Handle | Target | Scope.Scope> {
    const { current, hostState } = yield* Target;
    const target = yield* current;
    const shown = yield* given.at === undefined ? inspectTree(target, given) : inspectPoint(target, given, given.at);
    return { ...shown, ...(yield* hostState([target.watched.instance])) };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspect };
