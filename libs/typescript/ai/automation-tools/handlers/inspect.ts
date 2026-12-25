import type { Host } from '@rasm/darwin/host';
import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import type { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import type { ServerHandle } from '@rasm/mcp/server';
import { Array, type Duration, Effect, Function, Match, Option, Predicate, Queue, Record, Ref, Result, Schema, type Scope, Stream, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import type { ApplicationInterface } from '#/application-interface';
import { Target } from '#/target';
import type { TargetWatches } from '#/target-watches';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Given = Tool.Parameters<typeof Tools.inspect>;
type Node = ReturnType<InterfaceOutline['recall']>[number];
interface Settled {
    readonly read: InterfaceOutline;
    readonly event: Option.Option<InstanceEvent>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ATTRIBUTES = ['AXRole', 'AXSubrole', 'AXIdentifier', 'AXTitle', 'AXDescription', 'AXHelp', 'AXPosition', 'AXSize', 'AXEnabled', 'AXFocused'];
const sameElements = Schema.toEquivalence(InterfaceTree.mapFields(Struct.omit(['sequence'])));
const sameState = Option.makeEquivalence(Schema.toEquivalence(Instance.State));

const inspectPoint = Effect.fnUntraced(function* (target: ApplicationInterface, { in: within, space }: Given, point: typeof InterfaceElement.Point.Type) {
    const client = yield* AutomationClient;
    const { instance, state } = target.live;
    const toScreenPoint = yield* target.screenPointOf({ state, within, space });
    const { at, window } = yield* Effect.fromResult(toScreenPoint(point));
    const certain = window.pipe(Option.bindTo('window'), Option.getOrUndefined);
    const { matches, ...result } = yield* client.query({ instance, query: { root: { _tag: 'point', at, ...certain }, attributes: ATTRIBUTES } });
    const hits = yield* Effect.forEach(matches, (match) =>
        client.actions({ instance, ref: match.reference }).pipe(
            Effect.mapError(AutomationError.classify),
            Effect.result,
            Effect.map((actions) => ({ ...match, actions })),
        ),
    );
    return { hit: { ...result, at, ...certain, matches: hits } };
});

// --- [WAITING]

const changed = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, bound: Duration.Duration) {
    const client = yield* AutomationClient;
    const { instance } = target.live;
    const read = (event: Settled['event']) => Effect.map(target.read(), (index): Settled => ({ read: index, event }));
    const attempt = (event: Settled['event']) =>
        read(event).pipe(
            Effect.asSome,
            Effect.catchIf(AutomationError.hasReason('unanswered'), () => Effect.succeedNone),
        );
    const wakes = yield* Queue.unbounded<Settled['event']>();
    yield* Stream.merge(
        client.changes.pipe(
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
    const settled = yield* Stream.fromQueue(wakes).pipe(
        Stream.filter(
            (wake) =>
                !Option.exists(
                    Option.all([wake, first]),
                    ([
                        { sequence },
                        {
                            read: { tree },
                        },
                    ]) => sequence <= tree.sequence,
                ),
        ),
        Stream.mapEffect(attempt),
        Stream.filterMap(Result.fromOption(Function.constVoid)),
        Stream.tap((held) => Ref.set(latest, Option.some({ ...held, event: Option.none() }))),
        Stream.prepend(Option.toArray(first)),
        Stream.filter(({ read: { tree } }) => Option.match(before, { onNone: () => tree.sequence > 0 || tree.elements.some((element) => element._tag === 'container' && !InterfaceOutline.Kinds.menus(element.kind)), onSome: (held) => tree.sequence > held.tree.sequence && !sameElements(tree, held.tree) })),
        Stream.runHead,
        Effect.timeoutOption(bound),
    );
    const last = yield* Ref.get(latest);
    return yield* Option.match(Option.firstSomeOf([Option.flatten(settled), last]), { onSome: Effect.succeed, onNone: () => read(Option.none()) });
});

// --- [SCOPES]

const scopeOf = (node: Node, from: number) =>
    Match.value(node).pipe(
        Match.withReturnType<Option.Option<typeof InterfaceTree.Scope.Type>>(),
        Match.when({ live: true, element: { _tag: 'control', kind: 'collection' } }, ({ element: { ref } }) => Option.some({ _tag: 'rows', ref, from, count: Tools.rows })),
        Match.when({ live: true, element: { _tag: 'control', kind: 'text' } }, ({ element: { ref } }) => Option.some({ _tag: 'text', ref })),
        Match.when(InterfaceOutline.isMenuOpener, ({ element: { ref } }) => Option.some({ _tag: 'menu', ref })),
        Match.when({ live: true }, ({ containers }) => Option.some({ _tag: 'container', ref: Array.lastNonEmpty(containers).ref })),
        Match.orElse(() => Option.none()),
    );
const isShut = (read: InterfaceOutline, node: Node) => node.live && node.element._tag === 'control' && node.element.opens !== undefined && !read.isOpen(node.element.opens);

const readHeld = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, { in: within, from = 0, wait }: Given) {
    const known = Option.gen(function* () {
        const held = yield* wait === undefined ? before : Option.none();
        const node = yield* Option.flatMap(Option.fromUndefinedOr(within), (at) => Result.getSuccess(held.resolve(at)));
        const reading = yield* node.live && !isShut(held, node) ? scopeOf(node, from) : Option.none();
        return { node, reading };
    });
    const stated = yield* known.pipe(
        Option.map(({ node, reading }) =>
            target.read(reading).pipe(
                Effect.map((read) => (Array.isReadonlyArrayNonEmpty(read.tree.elements) ? Option.some({ read, event: Option.none<InstanceEvent>(), subject: Option.some(node), menu: Option.none<Node>(), reading: Option.some(reading), level: Option.some(read) }) : Option.none())),
                Effect.catchIf(AutomationError.hasReason('notOpen', 'absent'), () => Effect.succeedNone),
            ),
        ),
        Effect.transposeOption,
    );
    return Option.flatten(stated);
});
const readWhole = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, { in: within, from = 0, wait }: Given) {
    const { read: settled, event } = yield* (wait === undefined ? Effect.map(target.read(), (read): Settled => ({ read, event: Option.none() })) : changed(target, before, wait)).pipe(Effect.withSpan('Inspect.read', { attributes: { application: target.row.identifier } }));
    const read = yield* Predicate.isString(within) ? target.expand(settled, within) : Effect.succeed(settled);
    const subject = yield* Option.fromUndefinedOr(within).pipe(
        Result.transposeMapOption((at) => read.resolve(at)),
        Effect.fromResult,
    );
    const menu = Option.gen(function* () {
        const node = yield* Option.filter(subject, (each) => isShut(read, each));
        const { locator } = yield* 'locator' in node.element ? read.map.menu(node.element.locator) : Option.none();
        return yield* Array.findFirst(read.locate(locator), ({ live }) => !live);
    });
    const reading = Option.isNone(menu) ? Option.flatMap(subject, (node) => scopeOf(node, from)) : Option.none();
    const level = yield* reading.pipe(
        Option.map((scope) => target.read(scope)),
        Effect.transposeOption,
    );
    return { read, event, subject, menu, reading, level };
});

// --- [RESULTS]

const remember = Effect.fnUntraced(function* (target: ApplicationInterface, read: InterfaceOutline, nodes: readonly Extract<Node, { readonly live: false }>[]) {
    const refs = Array.isReadonlyArrayNonEmpty(nodes) ? yield* target.intern(nodes) : [];
    return Array.groupBy(
        Array.zipWith(nodes, refs, ({ above, name, containers: [owner], element, value }, ref) => {
            const label = Array.drop([...above, ...Option.toArray(name)], owner.trail.length);
            const within = Option.firstSomeOf([Option.flatMap(Array.head(read.locate(owner.locator)), Struct.get('uniquePath')), Option.map(Option.liftPredicate(owner.trail, Array.isReadonlyArrayNonEmpty), Array.join(' > '))]);
            return { within: Option.getOrElse(within, () => owner.kind), item: { ref, kind: element.kind, ...(Array.isReadonlyArrayNonEmpty(label) && { label: label.join(' > ') }), ...value.pipe(Option.bindTo('value'), Option.getOrUndefined) } };
        }),
        Struct.get('within'),
    );
});

const inspectTree = Effect.fnUntraced(function* (target: ApplicationInterface, given: Given) {
    const { from = 0, find, kind, unopened = false } = given;
    const isSearch = find !== undefined || kind !== undefined || unopened;
    const before = yield* target.last();
    const { read, event, subject, menu, reading, level } = yield* Effect.flatMap(readHeld(target, before, given), Option.match({ onSome: Effect.succeed, onNone: () => readWhole(target, before, given) }));
    const shown = level.pipe(
        Option.filter(({ tree }) => Array.isReadonlyArrayNonEmpty(tree.elements)),
        Option.getOrElse(() => read),
    );
    const opened = Option.exists(reading, ({ _tag }) => _tag === 'menu') ? Option.flatMap(level, (held) => Option.flatMap(Array.head(held.tree.elements), ({ ref }) => held.get(ref))) : Option.none();
    const focus = Option.firstSomeOf([menu, opened, subject]);
    const pages = yield* isSearch && Option.isNone(subject) && !unopened ? target.fill() : Effect.succeed([]);
    const merged = Option.getOrElse(yield* target.last(), () => read);
    const descendants = (ref: typeof InterfaceElement.Ref.Type): readonly Node[] => Option.toArray(shown.get(ref)).flatMap((node) => [node, ...node.element.children.flatMap((child) => descendants(child.ref))]);
    const under = Option.map(focus, (node) => (node.live ? Array.drop(descendants(node.element.ref), 1) : merged.recall(node.element.locator)));
    const among = unopened ? Option.some(merged.map.unopened.flatMap(({ control }) => merged.locate(control))) : under;
    const recalled = Option.match(focus, { onNone: Array.empty<Node>, onSome: (node) => (node.live ? [] : [node, ...merged.recall(node.element.locator)]) });
    const items = isSearch ? merged.find({ query: find ?? '', kind: Option.fromUndefinedOr(kind), among }) : recalled;
    const [live, past] = Array.partition(items, (node) => (node.live ? Result.succeed(node.element) : Result.fail(node)));
    const remembered = yield* remember(target, merged, past);
    const root = Option.flatMap(focus, (node) => (node.live ? shown.get(node.element.ref) : Option.none()));
    const { cursor, tool } = read.tree.pointer ?? {};
    const cursorTools = cursor?._tag === 'custom' ? Option.toArray(read.map.cursor(cursor.digest)).flatMap(Record.keys) : [];
    const next = Option.gen(function* () {
        const { ref } = yield* Option.filter(reading, InterfaceTree.Scope.isAnyOf(['rows']));
        const { element } = yield* shown.get(ref);
        const { total } = yield* Option.liftPredicate(element, InterfaceElement.isAnyOf(['control']));
        const listed = InterfaceOutline.rows(element);
        return yield* (total === undefined ? listed >= Tools.rows : total > from + listed) ? Option.some({ in: ref, from: from + listed }) : Option.none();
    });
    return {
        ...(!isSearch && Array.isReadonlyArrayEmpty(recalled) && { tree: Option.match(root, { onNone: () => shown.tree, onSome: ({ element }) => ({ ...shown.tree, elements: [element] }) }) }),
        ...((Array.isReadonlyArrayNonEmpty(live) || (isSearch && Array.isReadonlyArrayEmpty(past))) && { items: live.map((element) => ({ ...element, children: [] })) }),
        ...(Array.isReadonlyArrayNonEmpty(past) && { remembered: Record.map(remembered, Array.map(Struct.get('item'))) }),
        ...next.pipe(Option.bindTo('next'), Option.getOrUndefined),
        ...event.pipe(Option.map(Struct.get('change')), Option.bindTo('event'), Option.getOrUndefined),
        unread: pages.filter(({ total, read: rows }) => total > Result.getOrElse(rows, () => 0)).map(({ read: rows, ...page }) => ({ ...page, read: Result.mapError(rows, AutomationError.classify) })),
        cursorTools: cursorTools.filter((named) => named !== tool),
    };
});

const inspect = Effect.fnUntraced(function* (given: Given): Effect.fn.Return<Tool.Success<typeof Tools.inspect>, Error, ApplicationCatalog | AutomationClient | Host | InterfaceMaps | ServerHandle | TargetWatches | Scope.Scope> {
    const target = yield* Target.current;
    const shown = yield* given.at === undefined ? inspectTree(target, given) : inspectPoint(target, given, given.at);
    return { ...shown, ...(yield* Target.condition([target.live.instance])) };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspect };
