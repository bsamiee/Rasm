import { Action } from '@rasm/macos-automation/action';
import { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Array, Chunk, Data, Effect, Equal, Filter, Function, HashSet, Match, Option, Predicate, Ref, Result, Schema, Stream, Struct, Tuple, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { View } from '#/handlers/view';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Contact = Data.TaggedEnum<{ Key: Pick<typeof Action.Step.cases.key.Type, 'key' | 'text'>; Button: { readonly button: NonNullable<(typeof Action.Step.cases.pointer.Type)['button']> }; Wheel: object }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const Edges = { down: HashSet.add, up: HashSet.remove };
const Terminal = {
    accepted: { ends: false, unanswered: false },
    change: { ends: false, unanswered: false },
    value: { ends: false, unanswered: false },
    scrollLimit: { ends: false, unanswered: false },
    delivered: { ends: false, unanswered: false },
    posted: { ends: false, unanswered: false },
    unanswered: { ends: true, unanswered: true },
    exit: { ends: true, unanswered: false },
    unchanged: { ends: false, unanswered: false },
    skipped: { ends: true, unanswered: false },
} as const satisfies Record<(typeof Action.StepOutcome.Type)['proof'], { readonly ends: boolean; readonly unanswered: boolean }>;

// --- [MODELS] --------------------------------------------------------------------------

const Contact = Data.taggedEnum<Contact>();
const Unbatchable = { key: Schema.is(Element.KeyName.pick(['return', 'enter', 'escape'])), modifier: Schema.is(Element.Modifier.pick(['command', 'control'])), text: /[\n\r]/v };
const isPointerOperation = Schema.is(InterfaceDescription.Operation.cases.pointer);
const isValue = Schema.is(Element.Value);
const isOpening = Event.InstanceEvent.fields.change.isAnyOf(['opened', 'prompting']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const targetRef = Action.Step.match({ key: ({ at }) => Option.fromUndefinedOr(at), pointer: ({ pointer }) => Option.liftPredicate(pointer, Predicate.isNumber), press: ({ at }) => Option.some(at), hold: () => Option.none<number>() });
const edgeContact = Action.Step.matchOrElse(
    {
        key: (pressed) => Option.map(Option.fromUndefinedOr(pressed.edge), (side) => [side, Contact.Key(Struct.pick(pressed, ['key', 'text']))] as const),
        pointer: ({ edge, by, button = 'left' }) => Option.map(Option.fromUndefinedOr(edge), (side) => [side, by === undefined ? Contact.Button({ button }) : Contact.Wheel()] as const),
    },
    Option.none,
);
const isBatchable = Action.Step.match({ hold: Function.constTrue, press: Function.constFalse, pointer: ({ button, by }) => button === 'none' && by === undefined, key: ({ key, text = '', modifiers }) => !Unbatchable.key(key) && !Unbatchable.text.test(text) && !modifiers.some(Unbatchable.modifier) });
const ended = ({ outcomes }: { readonly outcomes: readonly Result.Result<typeof Action.StepOutcome.Type, unknown>[] }) => outcomes.some((outcome) => Result.isFailure(outcome) || Terminal[outcome.success.proof].ends);
const responding = Instance.State.matchOrElse({ running: ({ status }) => Instance.State.Status.guards.responding(status) }, Function.constFalse);
const locate = ({ element, containers }: Parameters<typeof InterfaceIndex.open>[1]) => (element._tag === 'control' ? Option.some({ container: Array.lastNonEmpty<{ readonly locator: string }>(containers).locator, control: element.locator }) : Option.none());
const read = (target: Effect.Success<typeof Target.current>) => Effect.flatMap(InterfaceIndex.lastOf(target.live.instance), Option.match({ onNone: () => InterfaceIndex.read(target), onSome: Effect.succeed }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Act = {
    run: Effect.fnUntraced(function* ({ steps, record = false, ...policy }: Tool.Parameters<typeof Tools.act>) {
        const target = yield* Target.current;
        const { live } = target;
        const [server, maps, { awaitRunning }, seen, side, linked] = yield* Effect.all([AutomationClient, InterfaceMap.Store, ToolCall, Ref.make(Chunk.empty<typeof Event.InstanceEvent.Type>()), View.Side, InterfaceIndex.Source]);
        yield* server.changes.pipe(
            Stream.filter(({ instance }) => instance === live.instance),
            Stream.runForEach((event) => Ref.update(seen, Chunk.append(event))),
            Effect.forkScoped({ startImmediately: true }),
        );
        const rounds = yield* Stream.runCollect(
            Stream.paginate(
                { state: live.state, rest: steps.map((step, index) => ({ index, step })) },
                Effect.fnUntraced(function* ({ state, rest }) {
                    const resolved = yield* Stream.fromIterable(rest).pipe(
                        Stream.mapAccumEffect(
                            () => HashSet.empty<Contact>(),
                            Effect.fnUntraced(
                                function* (_: HashSet.HashSet<Contact>, { index, step }: (typeof rest)[number]) {
                                    const { instance } = target.live;
                                    const plain = { index, opener: false, proving: Option.none<Omit<Parameters<InterfaceMap['prove']>[0], 'outcome'>>(), operation: Option.none<typeof InterfaceDescription.Operation.Type>() };
                                    const entry = (sent: typeof Action.Step.Type, stated: Partial<typeof plain> = {}) => ({ ...plain, ...stated, step: sent });
                                    const prepareTarget = Effect.fnUntraced(function* (at: number | string) {
                                        const aimed = yield* InterfaceIndex.aim(target, at);
                                        const held = yield* read(target);
                                        return yield* Match.valueTags(aimed, {
                                            Unread: ({ ref }) => Effect.succeed({ node: Option.none<Effect.Success<ReturnType<typeof InterfaceIndex.reach>>>(), held, ref, opening: Array.empty<ReturnType<typeof entry>>() }),
                                            Found: Effect.fnUntraced(function* ({ node }) {
                                                const openers = yield* Effect.fromResult(InterfaceIndex.open(held, node));
                                                const [ref, ...refs] = yield* Effect.forEach(Array.prepend(openers, node), (each) => InterfaceIndex.intern(instance, each), { concurrency: 'unbounded' });
                                                const opening = Array.zipWith(openers, refs, (opener, from) => entry(Action.Step.cases.press.make({ at: from }), { opener: true, proving: Option.map(locate(opener), (found) => ({ at: found, from: 'accessibility' as const })) }));
                                                return { node: Option.some(node), held, ref, opening };
                                            }),
                                        });
                                    });
                                    return yield* Match.valueTags(step, {
                                        hold: (held) => Effect.succeed([entry(held)]),
                                        key: ({ at, ...keyed }) => UndefinedOr.match(at, { onUndefined: () => Effect.succeed([entry(keyed)]), onDefined: (aim) => Effect.map(prepareTarget(aim), ({ ref, opening }) => [...opening, entry({ ...keyed, at: ref })]) }),
                                        pointer: Effect.fnUntraced(function* ({ in: within, _tag, ...pointing }) {
                                            const place = yield* Effect.cached(View.point(target, { state, within }));
                                            const aim = Match.type<typeof pointing.pointer>().pipe(
                                                Match.when(Predicate.or(Predicate.isNumber, Predicate.isString), (at) => Effect.map(prepareTarget(at), ({ ref, opening }) => ({ at: ref, windows: [], opening }))),
                                                Match.orElse((sample) =>
                                                    Effect.flatMap(place, (point) =>
                                                        Effect.fromResult(point(Tuple.pick(sample, [0, 1]))).pipe(
                                                            Effect.map(({ at: [x, y], windows }) => ({ at: Tuple.evolve(sample, [Function.constant(x), Function.constant(y)]), windows, opening: [] })),
                                                        ),
                                                    ),
                                                ),
                                            );
                                            const aims = yield* Effect.forEach(Array.prepend(pointing.path ?? [], pointing.pointer), aim, { concurrency: 'unbounded' });
                                            const [first, ...remaining] = aims;
                                            const held = yield* read(target);
                                            const regions = InterfaceIndex.list(held)
                                                .values()
                                                .flatMap(({ element }) => Option.toArray(Option.all({ ref: Option.some(element.ref), locator: InterfaceIndex.route(held, element.ref), frame: Option.fromUndefinedOr(element._tag === 'control' && element.kind === 'region' ? element.frame : undefined) })));
                                            const { at } = first;
                                            const canvas = Option.fromUndefinedOr(regions.find(Predicate.isNumber(at) ? ({ ref }) => ref === at : ({ frame: [[left, top], [width, height]] }) => at[0] >= left && at[0] < left + width && at[1] >= top && at[1] < top + height));
                                            const pointer = Predicate.isNumber(at) ? Option.match(canvas, { onNone: () => at, onSome: ({ frame: [[left, top], [width, height]] }) => Tuple.make(left + width / 2, top + height / 2) }) : at;
                                            const path = remaining.map(Struct.get('at'));
                                            const [refs, samples] = Array.partition(path, (each) => (Predicate.isNumber(each) ? Result.succeed(each) : Result.fail(each)));
                                            const operation =
                                                pointing.from !== undefined || policy.through !== undefined || Predicate.isNumber(pointer) || Array.isReadonlyArrayNonEmpty(refs)
                                                    ? Option.none()
                                                    : Option.flatMap(canvas, ({ locator }) => Option.liftPredicate({ _tag, locator, input: { ...pointing, pointer, path: samples } }, isPointerOperation));
                                            return [...aims.flatMap(Struct.get('opening')), entry({ _tag, ...pointing, pointer, path, ...Array.match(Array.dedupe(aims.flatMap(Struct.get('windows'))), { onEmpty: () => ({}), onNonEmpty: (windows) => ({ windows }) }) }, { operation })];
                                        }),
                                        press: Effect.fnUntraced(function* (pressed) {
                                            const { node, held, ref, opening } = yield* prepareTarget(pressed.at);
                                            const implicit = pressed.action === undefined && pressed.from === undefined && policy.through === undefined;
                                            const learned = implicit ? Option.flatMap(node, locate) : Option.none();
                                            const passed = Option.flatMap(learned, (at) => held.map.route(at));
                                            return [
                                                ...opening,
                                                entry(
                                                    { ...pressed, at: ref, ...Option.match(passed, { onNone: () => ({}), onSome: (from) => ({ from }) }) },
                                                    {
                                                        proving: Option.map(learned, (found) => ({ at: found, from: Option.getOrElse(passed, () => 'accessibility' as const) })),
                                                        operation: implicit ? Option.map(InterfaceIndex.route(held, ref), (locator) => ({ _tag: pressed._tag, locator, ...(isValue(pressed.to) && { to: pressed.to }) })) : Option.none(),
                                                    },
                                                ),
                                            ];
                                        }),
                                    });
                                },
                                (value, held) =>
                                    value.pipe(
                                        Effect.mapError(AutomationError.normalize),
                                        Effect.result,
                                        Effect.map((outcome) => {
                                            const nextHeld = Result.match(outcome, {
                                                onFailure: () => HashSet.empty<Contact>(),
                                                onSuccess: (entries) =>
                                                    Array.reduce(
                                                        Array.filterMap(
                                                            entries,
                                                            Filter.fromPredicateOption(({ step }) => edgeContact(step)),
                                                        ),
                                                        held,
                                                        (current, [edge, contact]) => Edges[edge](current, contact),
                                                    ),
                                            });
                                            return [nextHeld, [{ outcome, held: nextHeld }]] as const;
                                        }),
                                    ),
                            ),
                        ),
                        Stream.takeUntil(({ outcome, held }) => Result.isFailure(outcome) || outcome.success.some(({ operation }) => Option.isSome(operation)) || (HashSet.isEmpty(held) && !outcome.success.every(({ step }) => isBatchable(step)))),
                        Stream.map(Struct.get('outcome')),
                        Stream.runCollect,
                    );
                    const [ready, refusals] = Array.partition(resolved, Function.identity);
                    const left = Array.drop(rest, ready.length);
                    const entries = Array.dedupeWith(ready.flat(), (each, other) => each.opener && other.opener && Equal.equals(each.step, other.step));
                    const recording = record && entries.every(({ operation }) => Option.isNone(operation));
                    const groups = Array.match(entries, { onEmpty: () => [], onNonEmpty: (held) => Array.groupWith(held, (each, next) => Option.isNone(each.operation) && Option.isNone(next.operation)) });
                    const sent = yield* Stream.fromIterable(groups).pipe(
                        Stream.mapEffect(
                            Effect.fnUntraced(function* (group) {
                                const { operation, step } = Array.headNonEmpty(group);
                                const drawn: Option.Option<(typeof Action.Outcome.Type)['outcomes'][number]> = yield* Option.match(operation, {
                                    onNone: () => Effect.succeedNone,
                                    onSome: (payload) =>
                                        linked(target.row).pipe(
                                            Effect.flatMap(
                                                Option.match({
                                                    onNone: () => (payload._tag === 'pointer' ? Effect.succeedNone : AutomationToolsError.of({ _tag: 'Unsupported', capability: 'linkedSource' }, target.row.name)),
                                                    onSome: (from) => Effect.asSome(from.operate(payload)),
                                                }),
                                            ),
                                            Effect.match({
                                                onSuccess: Option.map((route) => Result.succeed(Action.StepOutcome.make({ proof: 'accepted', ...(Action.Route.guards.source(route) && { route }) }))),
                                                onFailure: (error) => Option.some(Result.fail(AutomationError.normalize(error))),
                                            }),
                                        ),
                                });
                                const source = recording ? Option.firstSomeOf([Option.map(View.front(state), (number): Capture['source'] => ({ _tag: 'windows', numbers: [number] })), Option.map(targetRef(step), (ref): Capture['source'] => ({ _tag: 'element', ref }))]) : Option.none();
                                const delivered = yield* Option.isNone(drawn)
                                    ? Effect.asSome(server.act({ instance: live.instance, steps: Array.map(group, Struct.get('step')), ...policy, ...Option.match(source, { onNone: () => ({}), onSome: (from) => ({ record: { source: from, longestSide: Option.some(side), keyFrameLimit: Tools.frames } }) }) }))
                                    : Effect.succeedNone;
                                const outcomes = Option.match(delivered, { onNone: () => Option.toArray(drawn), onSome: Struct.get('outcomes') });
                                return { entries: group, outcomes, acted: delivered, recording: Option.all({ source, frames: delivered.pipe(Option.flatMapNullishOr(Struct.get('frames'))) }) };
                            }),
                        ),
                        Stream.takeUntil(ended),
                        Stream.runCollect,
                    );
                    const unsent = Array.zipWith(left, Array.isReadonlyArrayEmpty(entries) ? refusals : [], (each, failure) => Result.fail({ ...each, failure }));
                    const next = { state: Array.findLast(sent, ({ acted }) => acted).pipe(Option.match({ onNone: () => state, onSome: Struct.get('state') })), rest: left };
                    const more = Array.isReadonlyArrayNonEmpty(left) && Array.isReadonlyArrayEmpty(unsent) && !Option.exists(Array.last(sent), ended) ? Option.some(next) : Option.none();
                    const needsInterface = left.some(({ step }) => step._tag === 'pointer' || step._tag === 'press' || (step._tag === 'key' && step.at !== undefined));
                    yield* Option.isSome(more) && responding(next.state) && needsInterface ? Effect.ignore(InterfaceIndex.read(target)) : Effect.void;
                    return [[...sent.map(Result.succeed), ...unsent], more] as const;
                }),
            ),
        );
        const [runs, refused] = Array.partition(rounds, Function.identity);
        const ran = runs.flatMap(({ entries, outcomes }) =>
            Array.zipWith(entries, outcomes, (entry, outcome) => ({ ...entry, outcome: Result.map(outcome, (step) => UndefinedOr.match(step.blockedBy, { onUndefined: () => step, onDefined: (blockedBy) => ({ ...step, blockedBy: entries[blockedBy]?.index ?? blockedBy }) })) })),
        );
        const acted = Array.filterMap(runs, (run) => Result.fromOption(run.acted, Function.constVoid));
        const state = Option.match(Array.last(acted), { onNone: () => live.state, onSome: Struct.get('state') });
        const observed = Chunk.toReadonlyArray(yield* Ref.get(seen));
        const closed = observed.flatMap(({ sequence, change }) => (Event.InstanceEvent.fields.change.guards.closed(change) ? [{ sequence, ref: change.container, facts: Array.fromNullishOr(change.front).map((front) => `front: ${front}`) }] : []));
        const closedRefs = new Set(closed.map(Struct.get('ref')));
        yield* Array.isReadonlyArrayNonEmpty(closed)
            ? Server.Handle.use((handle) =>
                  handle.update(
                      InterfaceIndex.Last,
                      Option.map((held) => closed.reduce(InterfaceIndex.close, held)),
                  ),
              )
            : Effect.void;
        const openedRefs = Array.dedupe(observed.flatMap(({ change }) => (isOpening(change) && !closedRefs.has(change.container) ? [change.container] : [])));
        const succeeded = ran.filter(({ outcome }) => Result.isSuccess(outcome));
        const last = yield* InterfaceIndex.lastOf(live.instance);
        const touched = Option.flatMap(last, (held) =>
            Option.all(
                succeeded.map(({ step }) =>
                    targetRef(step).pipe(
                        Option.flatMap((ref) => InterfaceIndex.get(held, ref)),
                        Option.map(({ containers }) => Array.lastNonEmpty(containers)),
                        Option.filter(({ kind }) => !InterfaceIndex.Kinds.transient(kind)),
                        Option.map(Struct.get('ref')),
                    ),
                ),
            ),
        );
        const refreshTargets = Option.match(touched, { onSome: (refs) => Option.some(Array.dedupe([...openedRefs, ...refs.filter((ref) => !closedRefs.has(ref))])), onNone: () => (Array.isReadonlyArrayNonEmpty(openedRefs) || closedRefs.size > 0 ? Option.some(openedRefs) : Option.none()) });
        yield* responding(state) && Array.isReadonlyArrayNonEmpty(succeeded)
            ? Option.match(refreshTargets, { onNone: () => Effect.ignore(InterfaceIndex.read(target)), onSome: (refs) => Effect.forEach(refs, (ref) => Effect.ignore(InterfaceIndex.read(target, { _tag: 'container', ref })), { concurrency: 'unbounded', discard: true }) })
            : Effect.void;
        yield* maps.use(live, ({ prove }) => prove(ran.flatMap(({ proving, operation, outcome }) => (Option.isSome(operation) ? [] : Option.toArray(proving).map((held) => ({ ...held, outcome }))))));
        yield* awaitRunning;
        const recorded = runs.flatMap(({ entries, recording }) =>
            Option.toArray(recording).map(({ source, frames }) => ({ source, frames: Result.map(frames, (taken) => taken.map(({ markers = [], ...frame }) => ({ ...frame, markers: markers.map((marker) => (marker._tag === 'step' ? { ...marker, index: entries[marker.index]?.index ?? marker.index } : marker)) }))) })),
        );
        yield* Effect.forEach(recorded, ({ source, frames }) => View.emitFrames({ instance: live.instance, state, before: live.state }, source, Result.getOrElse(frames, Array.empty)), { discard: true });
        const written = acted.flatMap(({ written: urls }) => Array.fromNullishOr(urls));
        return {
            steps: [...ran.map(({ index, opener, outcome }) => ({ index, opener, outcome })), ...refused.map(({ index, failure }) => ({ index, opener: false, outcome: Result.fail(failure) }))],
            state,
            ...Option.match(
                Array.findLast(acted, ({ diagnosis }) => diagnosis !== undefined),
                { onNone: () => ({}), onSome: Struct.pick(['diagnosis']) },
            ),
            ...Option.match(
                Array.findLast(acted, ({ pasteboard, pasteboardChange }) => pasteboard !== undefined || pasteboardChange !== undefined),
                { onNone: () => ({}), onSome: Struct.pick(['pasteboard', 'pasteboardChange']) },
            ),
            ...Array.match(written, { onEmpty: () => ({}), onNonEmpty: (urls) => ({ written: Result.map(Result.all(urls), Array.flatten) }) }),
            released: acted.flatMap(Struct.get('released')),
            ...Array.match(recorded, { onEmpty: () => ({}), onNonEmpty: (taken) => ({ frames: Result.map(Result.all(taken.map(Struct.get('frames'))), (all) => all.flat().map(Struct.omit(['png']))) }) }),
            events: observed,
            ...(yield* Target.condition(
                [live.instance],
                ran.some(({ outcome }) => Result.isFailure(outcome) || Terminal[outcome.success.proof].unanswered),
            )),
        } satisfies Tool.Success<typeof Tools.act>;
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Act };
