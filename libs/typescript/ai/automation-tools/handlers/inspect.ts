import type { Event } from '@rasm/macos-automation/application/event';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { Server } from '@rasm/mcp/server';
import { Array, Effect, Fiber, Match, Option, Record, Result, Schema, Stream, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [OPERATIONS] ----------------------------------------------------------------------

const descend = (read: InterfaceIndex, ref: typeof Element.Ref.Type): ReturnType<typeof InterfaceIndex.list> => Option.toArray(InterfaceIndex.get(read, ref)).flatMap((node) => [node, ...node.element.children.flatMap((child) => descend(read, child.ref))]);
const Inspect = {
    clipboard: Effect.fnUntraced(function* () {
        const [server, { live }] = yield* Effect.all([AutomationClient, Target.current]);
        const pasteboard = yield* server.pasteboard({ content: true });
        const ref = yield* Effect.flatMap(server.intern({ instance: live.instance, locators: [pasteboard.locator] }), (refs) => Effect.fromOption(Array.head(refs), () => AutomationToolsError.of({ _tag: 'NotInterned' }, pasteboard.locator)));
        return { clipboard: { ...pasteboard, ref }, ...(yield* Target.condition([live.instance])) } satisfies Tool.Success<typeof Tools.clipboard>;
    }, Effect.scoped),
    run: Effect.fnUntraced(function* ({ in: within, from = 0, wait, find, kind, unopened = false }: Tool.Parameters<typeof Tools.inspect>) {
        const [server, target, handle] = yield* Effect.all([AutomationClient, Target.current, Server.Handle]);
        const { row, live } = target;
        const searched = find !== undefined || kind !== undefined || unopened;
        const before = yield* InterfaceIndex.lastOf(live.instance);
        const next = yield* Option.fromUndefinedOr(wait).pipe(
            Option.map((bound) =>
                server.changes.pipe(
                    Stream.filter(({ instance }) => instance === live.instance),
                    Stream.runHead,
                    Effect.timeoutOption(bound),
                    Effect.map(Option.flatten),
                    Effect.forkScoped({ startImmediately: true }),
                ),
            ),
            Effect.transposeOption,
        );
        const settled = yield* InterfaceIndex.read(target).pipe(
            Effect.map((read) => ({ read, waited: Option.none<Option.Option<typeof Event.InstanceEvent.Type>>() })),
            Effect.catchIf(
                (failure) => Option.isSome(next) && Schema.is(AutomationError)(failure) && failure.reason._tag === 'Reported' && failure.reason.code === 'unanswered',
                (failure) =>
                    Option.match(next, {
                        onNone: () => Effect.fail(failure),
                        onSome: (fiber) =>
                            fiber.pipe(
                                Fiber.join,
                                Effect.flatMap((waited) => Effect.map(InterfaceIndex.read(target), (read) => ({ read, waited: Option.some(waited) }))),
                            ),
                    }),
            ),
            Effect.withSpan('Inspect.read', { attributes: { application: row.identifier } }),
        );
        const first = settled.read;
        const shouldWait = Option.match(before, { onNone: () => true, onSome: ({ tree }) => first.tree.sequence <= tree.sequence });
        const event: Option.Option<typeof Event.InstanceEvent.Type> = yield* Option.match(settled.waited, {
            onSome: (waited) => Effect.succeed(waited),
            onNone: () => Option.match(next, { onNone: () => Effect.succeedNone, onSome: (fiber) => (shouldWait ? Fiber.join(fiber) : fiber.pipe(Fiber.interrupt, Effect.as(Option.none()))) }),
        });
        const read = Option.isSome(event) && Option.isNone(settled.waited) ? yield* InterfaceIndex.read(target) : first;
        const scope = yield* Effect.fromResult(Option.fromUndefinedOr(within).pipe(Result.transposeMapOption((given) => InterfaceIndex.resolve(read, given))));
        const rememberedContainer = scope.pipe(
            Option.flatMap((node) => (node.live && node.element._tag === 'control' ? Option.some(node.element) : Option.none())),
            Option.filter(({ opens }) => opens !== undefined && !Option.exists(InterfaceIndex.get(read, opens), ({ element }) => element.ref === opens)),
            Option.flatMap(({ locator }) => read.map.menu(locator)),
            Option.flatMap(({ locator }) => Array.findFirst(InterfaceIndex.locate(read, locator), (each) => !each.live)),
        );
        const reading = (Option.isNone(rememberedContainer) ? scope : Option.none()).pipe(
            Option.flatMap((node): Option.Option<typeof Element.ReadScope.Type> =>
                Match.value(node).pipe(
                    Match.when({ live: true, element: { _tag: 'control', kind: 'collection' } }, ({ element }) => Option.some({ _tag: 'rows' as const, ref: element.ref, from, count: Tools.rows })),
                    Match.when({ live: true, element: { _tag: 'control', kind: 'text' } }, ({ element }) => Option.some({ _tag: 'text' as const, ref: element.ref })),
                    Match.whenOr(
                        { live: true, element: { _tag: 'control', kind: (held: (typeof Element.cases.control.Type)['kind']) => held !== 'choice', opens: Match.number } },
                        { live: true, element: { _tag: 'control', opensPopup: true }, containers: (held: Array.NonEmptyReadonlyArray<typeof Element.cases.container.Type>) => Array.lastNonEmpty(held).kind === 'menuBar' },
                        ({ element }) => Option.some({ _tag: 'menu' as const, ref: element.ref }),
                    ),
                    Match.when({ live: true }, ({ containers }) => Option.some({ _tag: 'container' as const, ref: Array.lastNonEmpty(containers).ref })),
                    Match.orElse(() => Option.none()),
                ),
            ),
        );
        const level = yield* Option.map(reading, (asked) => InterfaceIndex.read(target, asked)).pipe(Effect.transposeOption);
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
            ...(!searched && Option.isNone(remembered) && { tree: Option.match(focus, { onNone: () => shown.tree, onSome: ({ element }) => ({ ...shown.tree, elements: [element] }) }) }),
            ...Option.match(items, {
                onNone: () => ({}),
                onSome: (nodes) => ({
                    items: nodes.map((node): (typeof Tools.inspect.successSchema.fields.items.schema.value)['Type'] =>
                        node.live ? { ...node.element, children: [] } : { path: Option.getOrElse(Option.firstSomeOf([node.token, node.path]), () => node.element.kind), kind: node.element.kind, ...Option.match(node.value, { onNone: () => ({}), onSome: (value) => ({ value }) }) },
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
