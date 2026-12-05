import { Report } from '@rasm/agent-report';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { Event } from '@rasm/macos-automation/event';
import { Server } from '@rasm/mcp/server';
import { Array, Duration, Effect, Fiber, HashSet, Match, Number, Option, Record, Result, Stream, Struct, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { InterfaceIndex } from '#/interface-index';
import { Outline } from '#/outline';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [OPERATIONS] ----------------------------------------------------------------------

const descend = (read: InterfaceIndex, ref: typeof Element.Ref.Type): ReturnType<typeof InterfaceIndex.list> => Option.toArray(InterfaceIndex.get(read, ref)).flatMap((node) => [node, ...node.element.children.flatMap((child) => descend(read, child.ref))]);
const list = (collection: typeof Element.cases.control.Type) => collection.children.filter(Element.isAnyOf(['control'])).filter((child) => child.kind === 'row');
const Inspect = {
    run: Effect.fnUntraced(function* ({ in: within, after, wait, ...search }: Tool.Parameters<typeof Tools.inspect>) {
        const [server, target, handle] = yield* Effect.all([AutomationClient, Target.current, Server.Handle]);
        const { row, live } = target;
        if (within === Tools.Clipboard.literal) {
            const [subject, clipboard] = yield* Effect.all([Outline.subject(row.name, live), Effect.flatMap(server.pasteboard({ content: true }), (pasteboard) => Outline.clipboard(live.instance, pasteboard, true))]);
            return new Report({ rows: [...subject, ...clipboard] });
        }
        const { find: query, kind, unopened = false } = search;
        const searched = Option.liftPredicate(search, () => query !== undefined || kind !== undefined || unopened);
        const before = yield* InterfaceIndex.lastOf(live.instance);
        const next = yield* Option.fromUndefinedOr(wait).pipe(
            Option.map((seconds) =>
                server.changes.pipe(
                    Stream.filter(({ instance }) => instance === live.instance),
                    Stream.runHead,
                    Effect.timeoutOption(Duration.seconds(seconds)),
                    Effect.map(Option.flatten),
                    Effect.forkScoped({ startImmediately: true }),
                ),
            ),
            Effect.transposeOption,
        );
        const first = yield* InterfaceIndex.read(target).pipe(Effect.withSpan('Inspect.read', { attributes: { application: row.identifier } }));
        const shouldWait = Option.match(before, { onNone: () => true, onSome: ({ tree }) => first.tree.sequence <= tree.sequence });
        const event: Option.Option<typeof Event.InstanceEvent.Type> = yield* Option.match(next, {
            onNone: () => Effect.succeedNone,
            onSome: (fiber) => (shouldWait ? Fiber.join(fiber) : Effect.as(Fiber.interrupt(fiber), Option.none())),
        });
        const waited = Option.isSome(next) && shouldWait;
        const read = Option.isSome(event) ? yield* InterfaceIndex.read(target) : first;
        const idle = Option.fromUndefinedOr(wait).pipe(
            Option.filter(() => waited && Option.isNone(event)),
            Option.map((seconds) => `no change in ${Report.format.duration(Duration.seconds(seconds))}`),
        );
        const changed = event.pipe(
            Option.map(({ change }) => change),
            Option.filter(Event.InstanceEvent.fields.change.isAnyOf(['focused', 'value', 'selection'])),
            Option.map(({ control }) => control),
            Option.toArray,
            HashSet.fromIterable,
        );
        const resolve = (at: string | undefined) => Result.transposeMapOption(Option.fromUndefinedOr(at), (given) => InterfaceIndex.resolve(read, given));
        const [scope, start] = yield* Effect.fromResult(Result.all([resolve(within), resolve(after)]));
        const rememberedContainer = scope.pipe(
            Option.flatMap((node) => (node.live && node.element._tag === 'control' ? Option.some(node.element) : Option.none())),
            Option.filter(({ opens }) => opens !== undefined && !Option.exists(InterfaceIndex.get(read, opens), ({ element }) => element.ref === opens)),
            Option.flatMap(({ locator }) => read.map.menu(locator)),
            Option.flatMap(({ locator }) => Array.findFirst(InterfaceIndex.locate(read, locator), (each) => !each.live)),
        );
        const offset = start.pipe(
            Option.flatMap((node) => (node.live && node.element._tag === 'control' ? Option.fromUndefinedOr(node.element.index) : Option.none())),
            Option.match({ onNone: () => 0, onSome: Number.increment }),
        );
        const reading = Option.filter(scope, () => Option.isNone(rememberedContainer)).pipe(
            Option.flatMap((node): Option.Option<typeof Element.ReadScope.Type> =>
                Match.value(node).pipe(
                    Match.when({ live: true, element: { _tag: 'control', kind: 'collection' } }, ({ element }) => Option.some({ _tag: 'rows' as const, ref: element.ref, from: offset, count: Tools.rows })),
                    Match.when({ live: true, element: { _tag: 'control', kind: 'text' } }, ({ element }) => Option.some({ _tag: 'text' as const, ref: element.ref })),
                    Match.when({ live: true, element: { _tag: 'control', kind: (held: (typeof Element.cases.control.Type)['kind']) => held !== 'choice', opens: Match.number } }, ({ element }) => Option.some({ _tag: 'menu' as const, ref: element.ref })),
                    Match.when({ live: true }, ({ containers }) => Option.some({ _tag: 'container' as const, ref: Array.lastNonEmpty(containers).ref })),
                    Match.orElse(() => Option.none()),
                ),
            ),
        );
        const level = yield* Effect.transposeOption(Option.map(reading, (asked) => InterfaceIndex.read(target, asked)));
        const shown = Option.getOrElse(
            Option.filter(level, ({ tree }) => Array.isReadonlyArrayNonEmpty(tree.elements)),
            () => read,
        );
        const menu = Option.filter(level, () => Option.exists(reading, Element.ReadScope.isAnyOf(['menu']))).pipe(Option.flatMap((held) => Option.flatMap(Array.head(held.tree.elements), ({ ref }) => InterfaceIndex.get(held, ref))));
        const page = Option.filter(reading, Element.ReadScope.isAnyOf(['rows']));
        const at = Option.firstSomeOf([rememberedContainer, menu, scope]);
        const resume = Option.isSome(page) ? Option.none() : start;
        const pages = yield* Effect.when(InterfaceIndex.fill(target), Effect.succeed(Option.isSome(searched) && Option.isNone(scope) && !unopened));
        const unread: readonly Report['rows'][number][] = Option.getOrElse(pages, () => []).flatMap(({ token, count, read: fetched }) => {
            const left = count - Result.getOrElse(fetched, () => 0);
            const refused = Result.match(fetched, { onSuccess: Array.empty<string>, onFailure: ({ message }) => [message] });
            return left > 0 ? [{ head: [token], facts: [`${Report.format.count(left, Outline.noun('row'))} unread`, ...refused], call: Report.toolCall(Tools.inspect, { in: token }), pinned: true }] : [];
        });
        const merged = Option.getOrElse(yield* handle.get(InterfaceIndex.Last), () => read);
        const lines = yield* Effect.fromResult(
            Option.match(searched, {
                onNone: () => Outline.render(shown, { in: at, after: resume, changed }),
                onSome: (given) => {
                    const under = Option.map(at, (node) => (node.live ? Array.drop(descend(shown, node.element.ref), 1) : InterfaceIndex.recall(merged, node.element.locator)));
                    const among = unopened ? merged.map.coverage.openers.flatMap(({ control }) => InterfaceIndex.locate(merged, control)) : Option.getOrUndefined(under);
                    const found = InterfaceIndex.find(merged, query ?? '', Option.fromUndefinedOr(kind), among);
                    const none: readonly Report['rows'][number][] = Array.isReadonlyArrayEmpty(found) ? [{ head: [Outline.noun('match').other], value: Report.format.count(found.length) }] : [];
                    return Result.map(Outline.hits(merged, found, { ...given, ...UndefinedOr.map(within, (held) => ({ in: held })) }, resume), Array.appendAll([...none, ...unread]));
                },
            }),
        );
        const { tool: active, shortcut, help, holding = [], operations = [], cursor, draggingFrame } = read.tree.pointer ?? {};
        const others = Option.fromUndefinedOr(cursor).pipe(
            Option.filter(Element.Pointer.fields.cursor.schema.guards.custom),
            Option.flatMap(({ digest }) => read.map.cursor(digest)),
            Option.map((tools) => Record.keys(tools).filter((named) => named !== active)),
            Option.filter(Array.isArrayNonEmpty),
        );
        const pointed = [
            ...Array.fromNullishOr(shortcut).map(Outline.shortcut),
            ...Array.match(holding, { onEmpty: Array.empty, onNonEmpty: (keys) => [`holding ${Report.format.list(keys)}`] }),
            ...Array.match(operations, { onEmpty: Array.empty, onNonEmpty: (running) => [`running ${running.join(' then ')}`] }),
            ...Array.fromNullishOr(cursor).map(Element.Pointer.fields.cursor.schema.match({ system: ({ name }) => `cursor ${name}`, custom: () => 'custom cursor' })),
            ...Option.toArray(others).map((named) => `seen with tools ${Report.format.list(named)}`),
            ...(draggingFrame === undefined ? [] : ['dragging']),
            ...Array.fromNullishOr(help).map((text) => `help: ${Report.quoted(text)}`),
        ];
        const continuation = Option.gen(function* () {
            const asked = yield* page;
            const collection = yield* Option.filter(
                Option.map(InterfaceIndex.get(shown, asked.ref), ({ element }) => element),
                Element.isAnyOf(['control']),
            );
            const [rows, token] = [list(collection), InterfaceIndex.refer(collection.kind, collection.ref)];
            const last = yield* Array.last(rows);
            const left = UndefinedOr.map(collection.total, (total) => total - asked.from - rows.length);
            return yield* Option.liftPredicate({ head: ['more'], ...UndefinedOr.map(left, (count) => ({ value: Report.format.count(count) })), call: Report.toolCall(Tools.inspect, { ...Option.getOrUndefined(searched), in: token, after: InterfaceIndex.refer(last.kind, last.ref) }), pinned: true }, () =>
                UndefinedOr.match(left, { onUndefined: () => rows.length >= asked.count, onDefined: (count) => count > 0 }),
            );
        });
        const tokenOf = (ref: number) =>
            Option.getOrElse(
                Option.flatMap(InterfaceIndex.get(shown, ref), ({ token }) => token),
                () => InterfaceIndex.refer('action', ref),
            );
        const answer = Array.findFirst(InterfaceIndex.list(shown), ({ element }) => (element._tag === 'container' && element.prompting ? Option.some(element) : Option.none())).pipe(
            Option.flatMap((held) =>
                Option.map(Option.fromUndefinedOr(held.default ?? held.cancel), (ref) => ({
                    head: [InterfaceIndex.refer(held.kind, held.ref)],
                    facts: Struct.keys(Struct.pick(held, ['prompting'])),
                    call: Report.toolCall(Tools.act, { steps: [{ at: tokenOf(ref) }] }),
                    pinned: true,
                })),
            ),
        );
        return new Report({
            rows: [
                ...(yield* Outline.subject(row.name, live, { facts: Option.toArray(idle) })),
                ...(active === undefined && Array.isReadonlyArrayEmpty(pointed) ? [] : [{ head: ['pointer'], facts: pointed, ...(active === undefined ? {} : { value: active }) }]),
                ...lines,
                ...Option.toArray(continuation),
                ...Option.toArray(answer),
            ],
        });
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inspect };
