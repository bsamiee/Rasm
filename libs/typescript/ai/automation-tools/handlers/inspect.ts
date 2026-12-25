import type { Host } from '@rasm/darwin/host';
import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import type { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import type { ServerHandle } from '@rasm/mcp/server';
import type { SearchError } from '@rasm/search/errors';
import { Array, Effect, Function, Match, Option, Predicate, Queue, Record, Ref, Result, Schema, type Scope, Stream, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import type { RpcClientError } from 'effect/rpc';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { View } from '#/handlers/view';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sameTree = Schema.toEquivalence(InterfaceTree.mapFields(Struct.omit(['sequence'])));
const sameState = Schema.toEquivalence(Instance.State);

const descend = (read: InterfaceIndex, ref: typeof Element.Ref.Type): ReturnType<typeof InterfaceIndex.list> => Option.toArray(InterfaceIndex.get(read, ref)).flatMap((node) => [node, ...node.element.children.flatMap((child) => descend(read, child.ref))]);
const scopeFor = (node: Effect.Success<ReturnType<typeof InterfaceIndex.reach>>, from: number): Option.Option<typeof InterfaceTree.Scope.Type> =>
    Match.value(node).pipe(
        Match.when({ live: true, element: { _tag: 'control', kind: 'collection' } }, ({ element }) => Option.some({ _tag: 'rows' as const, ref: element.ref, from, count: Tools.rows })),
        Match.when({ live: true, element: { _tag: 'control', kind: 'text' } }, ({ element }) => Option.some({ _tag: 'text' as const, ref: element.ref })),
        Match.when(InterfaceIndex.isMenuOpener, ({ element }) => Option.some({ _tag: 'menu' as const, ref: element.ref })),
        Match.when({ live: true }, ({ containers }) => Option.some({ _tag: 'container' as const, ref: Array.lastNonEmpty(containers).ref })),
        Match.orElse(() => Option.none()),
    );
const inspectPoint = Effect.fnUntraced(function* ({ in: within, at: point, space }: Pick<Tool.Parameters<typeof Tools.inspect>, 'in' | 'space'> & { readonly at: typeof Element.Point.Type }) {
    const [server, target] = yield* Effect.all([AutomationClient, Target.current]);
    const { live } = target;
    const { instance } = live;
    const place = yield* View.point(target, { state: live.state, within, space });
    const { at, windows } = yield* Effect.fromResult(place(point));
    const window = windows.length === 1 ? windows[0] : undefined;
    const { matches, ...result } = yield* server.query({ instance, query: { root: { _tag: 'point', at, ...(window !== undefined && { window }) }, attributes: ['AXRole', 'AXSubrole', 'AXIdentifier', 'AXTitle', 'AXDescription', 'AXHelp', 'AXPosition', 'AXSize', 'AXEnabled', 'AXFocused'] } });
    const hit = yield* Effect.forEach(matches, (match) =>
        server.actions({ instance, ref: match.reference }).pipe(
            Effect.mapError(AutomationError.normalize),
            Effect.result,
            Effect.map((actions) => ({ ...match, actions })),
        ),
    );
    return { hit: { ...result, at, ...(window !== undefined && { window }), matches: hit }, ...(yield* Target.condition([instance])) } satisfies Tool.Success<typeof Tools.inspect>;
});
const inspectTree = Effect.fnUntraced(function* ({ in: within, from = 0, wait, find, kind, unopened = false }: Tool.Parameters<typeof Tools.inspect>) {
    const [server, target] = yield* Effect.all([AutomationClient, Target.current]);
    const { row, live } = target;
    const { instance } = live;
    const searched = find !== undefined || kind !== undefined || unopened;
    const before = yield* InterfaceIndex.lastOf(live.instance);
    const quiet = Option.none<InstanceEvent>();
    const current = (event: typeof quiet) => Effect.map(InterfaceIndex.read(target), (read) => ({ read, event }));
    const attempt = (event: typeof quiet) =>
        current(event).pipe(
            Effect.asSome,
            Effect.catchIf(AutomationError.refuses('unanswered'), () => Effect.succeed(Option.none<Effect.Success<ReturnType<typeof current>>>())),
        );
    const settle = UndefinedOr.match(wait, {
        onUndefined: () => current(quiet),
        onDefined: Effect.fnUntraced(function* (bound) {
            const wakes = yield* Queue.unbounded<Option.Option<InstanceEvent>>();
            yield* Stream.merge(
                server.changes.pipe(
                    Stream.filter(({ instance: observed, change }) => observed === instance && change._tag !== 'started'),
                    Stream.map(Option.some),
                ),
                SubscriptionRef.changes(server.running).pipe(
                    Stream.map((rows) => Option.map(Record.get(Instance.byInstance(rows), live.instance), Struct.get('state'))),
                    Stream.changesWith(Option.makeEquivalence(sameState)),
                    Stream.drop(1),
                    Stream.map(() => quiet),
                ),
            ).pipe(
                Stream.runForEach((wake) => Queue.offer(wakes, wake)),
                Effect.forkScoped({ startImmediately: true }),
            );
            const first = yield* attempt(quiet);
            const latest = yield* Ref.make(first);
            return yield* Stream.fromQueue(wakes).pipe(
                Stream.filter(Option.match({ onNone: Function.constTrue, onSome: ({ sequence }) => Option.match(first, { onNone: Function.constTrue, onSome: ({ read }) => sequence > read.tree.sequence }) })),
                Stream.mapEffect(attempt),
                Stream.filterMap(Result.fromOption(Function.constVoid)),
                Stream.tap(({ read }) => Ref.set(latest, Option.some({ read, event: quiet }))),
                Stream.prepend(Option.toArray(first)),
                Stream.filter(({ read }) => Option.match(before, { onNone: () => read.tree.sequence > 0 || read.tree.elements.some((element) => element._tag === 'container' && !InterfaceIndex.Kinds.menus(element.kind)), onSome: ({ tree }) => read.tree.sequence > tree.sequence && !sameTree(read.tree, tree) })),
                Stream.runHead,
                Effect.timeoutOption(bound),
                Effect.map(Option.flatten),
                Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => latest.pipe(Ref.get, Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => current(quiet) }))) })),
            );
        }),
    });
    const direct =
        wait === undefined
            ? yield* Option.all({ held: before, at: Option.fromUndefinedOr(within) }).pipe(
                  Option.flatMap(({ held, at }) =>
                      Result.getSuccess(InterfaceIndex.resolve(held, at)).pipe(
                          Option.filter((node) => node.live && (node.element._tag !== 'control' || node.element.opens === undefined || InterfaceIndex.isOpen(held, node.element.opens))),
                          Option.flatMap((node) => Option.map(scopeFor(node, from), (asked) => ({ node, asked }))),
                      ),
                  ),
                  Option.map(({ node, asked }) =>
                      InterfaceIndex.read(target, asked).pipe(
                          Effect.map((read) => (Array.isReadonlyArrayNonEmpty(read.tree.elements) ? Option.some({ read, node, asked }) : Option.none())),
                          Effect.catchIf(Predicate.or(AutomationError.refuses('notOpen'), AutomationError.refuses('absent')), () => Effect.succeedNone),
                      ),
                  ),
                  Effect.transposeOption,
                  Effect.map(Option.flatten),
              )
            : Option.none();
    const { read, event, scope, rememberedContainer, reading, level } = yield* Option.match(direct, {
        onSome: ({ read: scoped, node, asked }) => Effect.succeed({ read: scoped, event: quiet, scope: Option.some(node), rememberedContainer: Option.none<Effect.Success<ReturnType<typeof InterfaceIndex.reach>>>(), reading: Option.some<typeof InterfaceTree.Scope.Type>(asked), level: Option.some(scoped) }),
        onNone: Effect.fnUntraced(function* () {
            const settled = yield* settle.pipe(Effect.withSpan('Inspect.read', { attributes: { application: row.identifier } }));
            const expanded = yield* Option.fromUndefinedOr(within).pipe(
                Option.filter(Predicate.isString),
                Option.filter((given) => Result.match(InterfaceIndex.resolve(settled.read, given), { onFailure: Function.constTrue, onSuccess: (node) => !node.live && InterfaceIndex.Kinds.menu(Array.lastNonEmpty<Pick<typeof Element.cases.container.Type, 'kind'>>(node.containers).kind) })),
                Option.map((given) => InterfaceIndex.expand(target, settled.read, given)),
                Effect.transposeOption,
                Effect.map(Option.getOrElse(() => settled.read)),
            );
            const resolved = yield* Effect.fromResult(Option.fromUndefinedOr(within).pipe(Result.transposeMapOption((given) => InterfaceIndex.resolve(expanded, given))));
            const behind = resolved.pipe(
                Option.flatMap((node) => (node.live && node.element._tag === 'control' ? Option.some(node.element) : Option.none())),
                Option.filter(({ opens }) => opens !== undefined && !InterfaceIndex.isOpen(expanded, opens)),
                Option.flatMap(({ locator }) => expanded.map.menu(locator)),
                Option.flatMap(({ locator }) => Array.findFirst(InterfaceIndex.locate(expanded, locator), (each) => !each.live)),
            );
            const asked = Option.isNone(behind) ? Option.flatMap(resolved, (node) => scopeFor(node, from)) : Option.none();
            return { read: expanded, event: settled.event, scope: resolved, rememberedContainer: behind, reading: asked, level: yield* Option.map(asked, (scoped) => InterfaceIndex.read(target, scoped)).pipe(Effect.transposeOption) };
        }),
    });
    const shown = Option.filter(level, ({ tree }) => Array.isReadonlyArrayNonEmpty(tree.elements)).pipe(Option.getOrElse(() => read));
    const menu = Option.exists(reading, InterfaceTree.Scope.guards.menu) ? Option.flatMap(level, (held) => Option.flatMap(Array.head(held.tree.elements), ({ ref }) => InterfaceIndex.get(held, ref))) : Option.none();
    const at = Option.firstSomeOf([rememberedContainer, menu, scope]);
    const pages = yield* searched && Option.isNone(scope) && !unopened ? Effect.asSome(InterfaceIndex.fill(target)) : Effect.succeedNone;
    const unread = Option.getOrElse(pages, Array.empty)
        .filter(({ total, read: fetched }) => total > Result.getOrElse(fetched, () => 0))
        .map(({ read: fetched, ...page }) => ({ ...page, read: Result.mapError(fetched, AutomationError.normalize) }));
    const merged = Option.getOrElse(yield* InterfaceIndex.lastOf(instance), () => read);
    const remembered = Option.filter(at, (node) => !node.live);
    const under = Option.map(at, (node) => (node.live ? Array.drop(descend(shown, node.element.ref), 1) : InterfaceIndex.recall(merged, node.element.locator)));
    const among = unopened ? Option.some(merged.map.unopened.flatMap(({ control }) => InterfaceIndex.locate(merged, control))) : under;
    const items = searched ? Option.some(InterfaceIndex.find(merged, { query: find ?? '', kind: Option.fromUndefinedOr(kind), among })) : Option.map(remembered, (node) => [node, ...InterfaceIndex.recall(merged, node.element.locator)]);
    const [shownNodes, recalledNodes] = Array.partition(Option.getOrElse(items, Array.empty), (node) => (node.live ? Result.succeed(node.element) : Result.fail(node)));
    const refs = yield* Array.match(recalledNodes, { onEmpty: () => Effect.succeed(Array.empty<typeof Element.Ref.Type>()), onNonEmpty: (held) => InterfaceIndex.intern(live.instance, held) });
    const recalled = Array.groupBy(
        Array.zipWith(recalledNodes, refs, (node, ref) => {
            const owner = Array.headNonEmpty(node.containers);
            const holder = Array.head(InterfaceIndex.locate(merged, owner.locator));
            const label = Array.drop([...node.above, ...Option.toArray(node.name)], owner.trail.length);
            return {
                within: Option.getOrElse(Option.firstSomeOf([Option.flatMap(holder, ({ token }) => token), Option.liftPredicate(owner.trail, Array.isReadonlyArrayNonEmpty).pipe(Option.map(Array.join(' > ')))]), () => owner.kind),
                item: { ref, kind: node.element.kind, ...(Array.isReadonlyArrayNonEmpty(label) && { label: label.join(' > ') }), ...Option.match(node.value, { onNone: () => ({}), onSome: (value) => ({ value }) }) },
            };
        }),
        Struct.get('within'),
    );
    const focus = at.pipe(
        Option.filter((node) => node.live),
        Option.flatMap((node) => InterfaceIndex.get(shown, node.element.ref)),
    );
    const collection = Option.filter(reading, InterfaceTree.Scope.isAnyOf(['rows'])).pipe(
        Option.flatMap(({ ref }) => InterfaceIndex.get(shown, ref)),
        Option.map(({ element }) => element),
        Option.filter(Element.isAnyOf(['control'])),
    );
    const page = Option.flatMap(collection, (held) => {
        const listed = Array.countBy(held.children, (child) => child._tag === 'control' && child.kind === 'row');
        return UndefinedOr.match(held.total, { onUndefined: () => listed >= Tools.rows, onDefined: (total) => total > from + listed }) ? Option.some({ in: held.ref, from: from + listed }) : Option.none();
    });
    const { cursor, tool } = read.tree.pointer ?? {};
    const cursorTools = Option.fromUndefinedOr(cursor).pipe(
        Option.filter(InterfaceTree.Pointer.fields.cursor.schema.guards.custom),
        Option.flatMap(({ digest }) => read.map.cursor(digest)),
        Option.map((tools) => Record.keys(tools).filter((named) => named !== tool)),
        Option.getOrElse(Array.empty<string>),
    );
    return {
        ...(!searched && Option.isNone(remembered) && { tree: Option.match(focus, { onNone: () => shown.tree, onSome: ({ element }) => ({ ...shown.tree, elements: [element] }) }) }),
        ...((Array.isReadonlyArrayNonEmpty(shownNodes) || (searched && Record.isEmptyReadonlyRecord(recalled))) && { items: shownNodes.map((element) => ({ ...element, children: [] })) }),
        ...(!Record.isEmptyReadonlyRecord(recalled) && { remembered: Record.map(recalled, (entries) => entries.map(Struct.get('item'))) }),
        ...Option.match(page, { onNone: () => ({}), onSome: (more) => ({ next: more }) }),
        ...Option.match(event, { onNone: () => ({}), onSome: ({ change }) => ({ event: change }) }),
        unread,
        cursorTools,
        ...(yield* Target.condition([live.instance])),
    } satisfies Tool.Success<typeof Tools.inspect>;
});

const Inspect = {
    clipboard: Effect.fnUntraced(function* (): Effect.fn.Return<Tool.Success<typeof Tools.clipboard>, AutomationError | AutomationToolsError | RpcClientError.RpcClientError | SearchError, ApplicationCatalog | AutomationClient | Host | ServerHandle | Scope.Scope> {
        const [server, { live }] = yield* Effect.all([AutomationClient, Target.current]);
        const pasteboard = yield* server.pasteboard({ content: true });
        const ref = yield* Effect.flatMap(server.intern({ instance: live.instance, locators: [pasteboard.locator] }), (refs) => Effect.fromOption(Array.head(refs), () => AutomationToolsError.of({ _tag: 'NotInterned' }, Tools.clipboard.name)));
        return { clipboard: { ...pasteboard, ref }, ...(yield* Target.condition([live.instance])) };
    }, Effect.scoped),
    run: Effect.fnUntraced(function* (given: Tool.Parameters<typeof Tools.inspect>): Effect.fn.Return<Tool.Success<typeof Tools.inspect>, Error, ApplicationCatalog | AutomationClient | Host | InterfaceMap | ServerHandle | Scope.Scope> {
        return yield* given.at === undefined ? inspectTree(given) : inspectPoint({ ...given, at: given.at });
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inspect };
