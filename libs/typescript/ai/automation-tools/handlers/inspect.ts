import type { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { Server } from '@rasm/mcp/server';
import { Array, Effect, Function, Match, Option, Predicate, Queue, Record, Result, Schema, Stream, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [MODELS] --------------------------------------------------------------------------

const sameTree = Schema.toEquivalence(Element.InterfaceTree.mapFields(Struct.omit(['sequence'])));
const sameState = Schema.toEquivalence(Instance.State);
const isUnanswered = (failure: unknown) => Schema.is(AutomationError)(failure) && failure.reason._tag === 'Reported' && failure.reason.code === 'unanswered';

// --- [OPERATIONS] ----------------------------------------------------------------------

const descend = (read: InterfaceIndex, ref: typeof Element.Ref.Type): ReturnType<typeof InterfaceIndex.list> => Option.toArray(InterfaceIndex.get(read, ref)).flatMap((node) => [node, ...node.element.children.flatMap((child) => descend(read, child.ref))]);
const scopeFor = (node: Effect.Success<ReturnType<typeof InterfaceIndex.reach>>, from: number): Option.Option<typeof Element.ReadScope.Type> =>
    Match.value(node).pipe(
        Match.when({ live: true, element: { _tag: 'control', kind: 'collection' } }, ({ element }) => Option.some({ _tag: 'rows' as const, ref: element.ref, from, count: Tools.rows })),
        Match.when({ live: true, element: { _tag: 'control', kind: 'text' } }, ({ element }) => Option.some({ _tag: 'text' as const, ref: element.ref })),
        Match.when(InterfaceIndex.isMenuOpener, ({ element }) => Option.some({ _tag: 'menu' as const, ref: element.ref })),
        Match.when({ live: true }, ({ containers }) => Option.some({ _tag: 'container' as const, ref: Array.lastNonEmpty(containers).ref })),
        Match.orElse(() => Option.none()),
    );
const Inspect = {
    clipboard: Effect.fnUntraced(function* () {
        const [server, { live }] = yield* Effect.all([AutomationClient, Target.current]);
        const pasteboard = yield* server.pasteboard({ content: true });
        const ref = yield* Effect.flatMap(server.intern({ instance: live.instance, locators: [pasteboard.locator] }), (refs) => Effect.fromOption(Array.head(refs), () => AutomationToolsError.of({ _tag: 'NotInterned' }, pasteboard.locator)));
        return { clipboard: { ...Struct.omit(pasteboard, ['locator']), ref }, ...(yield* Target.condition([live.instance])) } satisfies Tool.Success<typeof Tools.clipboard>;
    }, Effect.scoped),
    run: Effect.fnUntraced(function* ({ in: within, from = 0, wait, find, kind, unopened = false }: Tool.Parameters<typeof Tools.inspect>) {
        const [server, target, handle] = yield* Effect.all([AutomationClient, Target.current, Server.Handle]);
        const { row, live } = target;
        const searched = find !== undefined || kind !== undefined || unopened;
        const before = yield* InterfaceIndex.lastOf(live.instance);
        const wakes = yield* Option.fromUndefinedOr(wait).pipe(
            Option.map((bound) =>
                Effect.gen(function* () {
                    const queue = yield* Queue.unbounded<Option.Option<typeof Event.InstanceEvent.Type>>();
                    yield* server.changes.pipe(
                        Stream.filter(({ instance, change }) => instance === live.instance && change._tag !== 'started'),
                        Stream.runForEach((changed) => Queue.offer(queue, Option.some(changed))),
                        Effect.forkScoped({ startImmediately: true }),
                    );
                    yield* SubscriptionRef.changes(server.running).pipe(
                        Stream.map((rows) => Option.map(Record.get(Instance.byInstance(rows), live.instance), Struct.get('state'))),
                        Stream.changesWith(Option.makeEquivalence(sameState)),
                        Stream.drop(1),
                        Stream.runForEach(() => Queue.offer(queue, Option.none())),
                        Effect.forkScoped({ startImmediately: true }),
                    );
                    return { bound, queue };
                }),
            ),
            Effect.transposeOption,
        );
        const direct = Option.isNone(wakes)
            ? yield* Option.all({ held: before, at: Option.fromUndefinedOr(within) }).pipe(
                  Option.flatMap(({ held, at }) =>
                      Result.getSuccess(InterfaceIndex.resolve(held, at)).pipe(
                          Option.filter((node) => {
                              const opens = node.live && node.element._tag === 'control' ? node.element.opens : undefined;
                              return node.live && (opens === undefined || Option.exists(InterfaceIndex.get(held, opens), ({ element }) => element.ref === opens));
                          }),
                          Option.flatMap((node) => Option.map(scopeFor(node, from), (asked) => ({ node, asked }))),
                      ),
                  ),
                  Option.map(({ node, asked }) =>
                      InterfaceIndex.read(target, asked).pipe(
                          Effect.map((read) => (Array.isReadonlyArrayNonEmpty(read.tree.elements) ? Option.some({ read, node, asked }) : Option.none())),
                          Effect.catchIf(
                              (failure) => Schema.is(AutomationError)(failure) && (failure.reason._tag === 'NotOpen' || failure.reason._tag === 'Absent'),
                              () => Effect.succeedNone,
                          ),
                      ),
                  ),
                  Effect.transposeOption,
                  Effect.map(Option.flatten),
              )
            : Option.none();
        const settled = yield* Option.match(direct, {
            onSome: ({ read }) => Effect.succeed({ read, event: Option.none<typeof Event.InstanceEvent.Type>(), waited: false }),
            onNone: () =>
                InterfaceIndex.read(target).pipe(
                    Effect.map((read) => ({ read, event: Option.none<typeof Event.InstanceEvent.Type>(), waited: false })),
                    Effect.catchIf(
                        (failure) => Option.isSome(wakes) && isUnanswered(failure),
                        (failure) =>
                            Option.match(wakes, {
                                onNone: () => Effect.fail(failure),
                                onSome: ({ bound, queue }) =>
                                    Stream.fromQueue(queue).pipe(
                                        Stream.mapEffect((wake) =>
                                            InterfaceIndex.read(target).pipe(
                                                Effect.map((read) => Option.some({ read, event: wake })),
                                                Effect.catchIf(isUnanswered, () => Effect.succeedNone),
                                            ),
                                        ),
                                        Stream.filterMap(Result.fromOption(Function.constVoid)),
                                        Stream.runHead,
                                        Effect.timeoutOption(bound),
                                        Effect.map(Option.flatten),
                                        Effect.flatMap(Option.match({ onSome: (found) => Effect.succeed({ ...found, waited: true }), onNone: () => Effect.map(InterfaceIndex.read(target), (read) => ({ read, event: Option.none<typeof Event.InstanceEvent.Type>(), waited: true })) })),
                                    ),
                            }),
                    ),
                    Effect.withSpan('Inspect.read', { attributes: { application: row.identifier } }),
                ),
        });
        const first = settled.read;
        const shouldWait =
            !settled.waited && Option.match(before, { onNone: () => first.tree.sequence === 0 && !first.tree.elements.some((element) => element._tag === 'container' && element.kind !== 'menuBar' && element.kind !== 'menu'), onSome: ({ tree }) => first.tree.sequence <= tree.sequence || sameTree(first.tree, tree) });
        const woke = yield* shouldWait
            ? Option.match(wakes, {
                  onNone: () => Effect.succeedNone,
                  onSome: ({ bound, queue }) =>
                      Stream.fromQueue(queue).pipe(
                          Stream.filter((wake) => Option.match(wake, { onNone: Function.constTrue, onSome: ({ sequence }) => sequence > first.tree.sequence })),
                          Stream.runHead,
                          Effect.timeoutOption(bound),
                          Effect.map(Option.flatten),
                      ),
              })
            : Effect.succeedNone;
        const event = Option.orElse(settled.event, () => Option.flatten(woke));
        const current = Option.isSome(woke) ? yield* InterfaceIndex.read(target) : first;
        const read = yield* Option.isSome(direct)
            ? Effect.succeed(current)
            : Option.fromUndefinedOr(within).pipe(
                  Option.filter(Predicate.isString),
                  Option.filter((given) => Result.match(InterfaceIndex.resolve(current, given), { onFailure: Function.constTrue, onSuccess: (node) => !node.live && Array.lastNonEmpty<Pick<typeof Element.cases.container.Type, 'kind'>>(node.containers).kind === 'menu' })),
                  Option.map((given) => InterfaceIndex.expand(target, current, given)),
                  Effect.transposeOption,
                  Effect.map(Option.getOrElse(() => current)),
              );
        const scope = yield* Option.match(direct, { onSome: ({ node }) => Effect.succeedSome(node), onNone: () => Effect.fromResult(Option.fromUndefinedOr(within).pipe(Result.transposeMapOption((given) => InterfaceIndex.resolve(read, given)))) });
        const rememberedContainer = scope.pipe(
            Option.flatMap((node) => (node.live && node.element._tag === 'control' ? Option.some(node.element) : Option.none())),
            Option.filter(({ opens }) => opens !== undefined && !Option.exists(InterfaceIndex.get(read, opens), ({ element }) => element.ref === opens)),
            Option.flatMap(({ locator }) => read.map.menu(locator)),
            Option.flatMap(({ locator }) => Array.findFirst(InterfaceIndex.locate(read, locator), (each) => !each.live)),
        );
        const reading = Option.match(direct, { onSome: ({ asked }) => Option.some(asked), onNone: () => Option.flatMap(Option.isNone(rememberedContainer) ? scope : Option.none(), (node) => scopeFor(node, from)) });
        const level = yield* Option.match(direct, { onSome: ({ read: scoped }) => Effect.succeedSome(scoped), onNone: () => Option.map(reading, (asked) => InterfaceIndex.read(target, asked)).pipe(Effect.transposeOption) });
        const shown = Option.filter(level, ({ tree }) => Array.isReadonlyArrayNonEmpty(tree.elements)).pipe(Option.getOrElse(() => read));
        const menu = Option.exists(reading, Element.ReadScope.guards.menu) ? Option.flatMap(level, (held) => Option.flatMap(Array.head(held.tree.elements), ({ ref }) => InterfaceIndex.get(held, ref))) : Option.none();
        const at = Option.firstSomeOf([rememberedContainer, menu, scope]);
        const pages = yield* searched && Option.isNone(scope) && !unopened ? Effect.asSome(InterfaceIndex.fill(target)) : Effect.succeedNone;
        const unread = Option.getOrElse(pages, Array.empty)
            .filter(({ total, read: fetched }) => total > Result.getOrElse(fetched, () => 0))
            .map(({ read: fetched, ...page }) => ({ ...page, read: Result.mapError(fetched, AutomationError.normalize) }));
        const merged = Option.getOrElse(yield* handle.get(InterfaceIndex.Last), () => read);
        const remembered = Option.filter(at, (node) => !node.live);
        const under = Option.map(at, (node) => (node.live ? Array.drop(descend(shown, node.element.ref), 1) : InterfaceIndex.recall(merged, node.element.locator)));
        const among = unopened ? Option.some(merged.map.unopened.flatMap(({ control }) => InterfaceIndex.locate(merged, control))) : under;
        const items = searched ? Option.some(InterfaceIndex.find(merged, { query: find ?? '', kind: Option.fromUndefinedOr(kind), among })) : Option.map(remembered, (node) => [node, ...InterfaceIndex.recall(merged, node.element.locator)]);
        const focus = at.pipe(
            Option.filter((node) => node.live),
            Option.flatMap((node) => InterfaceIndex.get(shown, node.element.ref)),
        );
        const collection = Option.filter(reading, Element.ReadScope.isAnyOf(['rows'])).pipe(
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
            Option.filter(Element.Pointer.fields.cursor.schema.guards.custom),
            Option.flatMap(({ digest }) => read.map.cursor(digest)),
            Option.map((tools) => Record.keys(tools).filter((named) => named !== tool)),
            Option.filter(Array.isArrayNonEmpty),
        );
        return {
            ...(!searched && Option.isNone(remembered) && { tree: Tools.presentTree(Option.match(focus, { onNone: () => shown.tree, onSome: ({ element }) => ({ ...shown.tree, elements: [element] }) })) }),
            ...Option.match(items, {
                onNone: () => ({}),
                onSome: (nodes) => ({
                    items: nodes.map((node): (typeof Tools.inspect.successSchema.fields.items.schema.value)['Type'] =>
                        node.live ? Tools.presentElement({ ...node.element, children: [] }) : { path: Option.getOrElse(Option.firstSomeOf([node.token, node.path]), () => node.element.kind), kind: node.element.kind, ...Option.match(node.value, { onNone: () => ({}), onSome: (value) => ({ value }) }) },
                    ),
                }),
            }),
            ...Option.match(page, { onNone: () => ({}), onSome: (more) => ({ next: more }) }),
            ...Option.match(event, { onNone: () => ({}), onSome: (changed) => ({ event: changed }) }),
            ...(Array.isReadonlyArrayNonEmpty(unread) && { unread }),
            ...Option.match(cursorTools, { onNone: () => ({}), onSome: (tools) => ({ cursorTools: tools }) }),
            ...(yield* Target.condition([live.instance])),
        } satisfies Tool.Success<typeof Tools.inspect>;
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inspect };
