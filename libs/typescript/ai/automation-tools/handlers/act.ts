import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import type { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { ServerHandle } from '@rasm/mcp/server';
import { Array, Chunk, Data, Effect, Equal, Filter, Function, HashSet, Match, Option, Predicate, Ref, Result, Schema, Stream, Struct, Tuple, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { View } from '#/handlers/view';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Contact = Data.TaggedEnum<{ Key: Pick<typeof Action.Step.cases.key.Type, 'key' | 'text'>; Button: { readonly button: NonNullable<(typeof Action.Step.cases.pointer.Type)['button']> }; Wheel: object }>;
const Contact = Data.taggedEnum<Contact>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPointerOperation = Schema.is(InterfaceDescription.Operation.cases.pointer);
const isScopedReference = Schema.is(InterfaceQuery.Reference);
const isSample = Schema.is(Action.Gesture.fields.pointer);
const isOpening = InstanceEvent.fields.change.isAnyOf(['opened', 'prompting']);
const mayHaveRun = AutomationError.refuses('unansweredMayHaveRun');

const targetRef = Action.Step.match({ key: ({ at }) => Option.liftPredicate(at, Predicate.isNumber), pointer: ({ pointer }) => Option.liftPredicate(pointer, Predicate.isNumber), press: ({ at }) => Option.liftPredicate(at, Predicate.isNumber), hold: () => Option.none<number>() });
const edgeContact = Action.Step.matchOrElse(
    {
        key: (pressed) => Option.map(Option.fromUndefinedOr(pressed.edge), (side) => [side, Contact.Key(Struct.pick(pressed, ['key', 'text']))] as const),
        pointer: ({ edge, by, button = 'left' }) => Option.map(Option.fromUndefinedOr(edge), (side) => [side, by === undefined ? Contact.Button({ button }) : Contact.Wheel()] as const),
    },
    Option.none,
);
const Edges = { down: HashSet.add, up: HashSet.remove };
const Unbatchable = { key: Schema.is(Shortcut.KeyName.pick(['return', 'enter', 'escape'])), modifier: Schema.is(Shortcut.Modifier.pick(['command', 'control'])), text: /[\n\r]/v };
const isBatchable = Action.Step.match({ hold: Function.constTrue, press: Function.constFalse, pointer: ({ button, by }) => button === 'none' && by === undefined, key: ({ key, text = '', modifiers }) => !Unbatchable.key(key) && !Unbatchable.text.test(text) && !modifiers.some(Unbatchable.modifier) });
const unanswered = ({ proof, tried }: typeof Action.StepOutcome.Type) => proof === 'unanswered' || (proof === 'posted' && Option.exists(Array.last(tried), ({ failure }) => mayHaveRun(failure)));
const ended = ({ outcomes }: Pick<typeof Action.Outcome.Type, 'outcomes'>) => outcomes.some((outcome) => Result.match(outcome, { onFailure: Function.constTrue, onSuccess: (step) => step.proof === 'exit' || step.proof === 'skipped' || unanswered(step) }));
const responding = Instance.State.matchOrElse({ running: ({ status }) => Instance.State.Status.guards.responding(status) }, Function.constFalse);
const locate = ({ element, containers }: Parameters<typeof InterfaceIndex.open>[1]) => (element._tag === 'control' ? Option.some({ container: Array.lastNonEmpty<{ readonly locator: string }>(containers).locator, control: element.locator }) : Option.none());
const read = (target: Effect.Success<typeof Target.current>) => Effect.flatMap(InterfaceIndex.lastOf(target.live.instance), Option.match({ onNone: () => InterfaceIndex.read(target), onSome: Effect.succeed }));

const Act = {
    run: Effect.fnUntraced(function* ({ steps, into, record = into !== undefined, ...policy }: Tool.Parameters<typeof Tools.act>) {
        const target = yield* Target.current;
        const { live } = target;
        const [server, maps, { awaitRunning }, seen, side, linked] = yield* Effect.all([AutomationClient, InterfaceMap.Store, ToolCall, Ref.make(Chunk.empty<InstanceEvent>()), View.Side, InterfaceIndex.Source]);
        const sourceClient = yield* Effect.cached(linked(target.row));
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
                                                const [ref, ...refs] = yield* InterfaceIndex.intern(instance, Array.prepend(openers, node));
                                                const opening = Array.zipWith(openers, refs, (opener, from) => entry(Action.Step.cases.press.make({ at: from }), { opener: true, proving: Option.map(locate(opener), (found) => ({ at: found, from: 'accessibility' as const })) }));
                                                return { node: Option.some(node), held, ref, opening };
                                            }),
                                        });
                                    });
                                    return yield* Match.valueTags(step, {
                                        hold: (held) => Effect.succeed([entry(held)]),
                                        key: ({ at, ...keyed }) =>
                                            Match.value(at).pipe(
                                                Match.when(Predicate.isUndefined, () => Effect.succeed([entry(keyed)])),
                                                Match.when(isScopedReference, (scoped) => Effect.succeed([entry({ ...keyed, at: scoped })])),
                                                Match.orElse((aim) => Effect.map(prepareTarget(aim), ({ ref, opening }) => [...opening, entry({ ...keyed, at: ref })])),
                                            ),
                                        pointer: Effect.fnUntraced(function* ({ in: within, space, _tag, ...pointing }) {
                                            const place = yield* Effect.cached(View.point(target, { state, within, space }));
                                            const aim = Match.type<typeof pointing.pointer>().pipe(
                                                Match.when(Predicate.or(Predicate.isNumber, Predicate.isString), (at) => Effect.map(prepareTarget(at), ({ ref, opening }) => ({ at: ref, windows: [], opening }))),
                                                Match.when(isScopedReference, (at) => Effect.succeed({ at, windows: [], opening: [] })),
                                                Match.orElse((sample) => Effect.flatMap(place, (point) => Effect.fromResult(point(Tuple.pick(sample, [0, 1]))).pipe(Effect.map(({ at: [x, y], windows }) => ({ at: Tuple.evolve(sample, [Function.constant(x), Function.constant(y)]), windows, opening: [] }))))),
                                            );
                                            const aims = yield* Effect.forEach(Array.prepend(pointing.path ?? [], pointing.pointer), aim);
                                            const [first, ...remaining] = aims;
                                            yield* remaining.some(({ opening }) => opening.some(({ step: opener }) => !first.opening.some((earlier) => Equal.equals(earlier.step, opener))))
                                                ? AutomationError.of({ _tag: 'notOpen' }, 'pointer path', { values: ['open the waypoint’s container before starting the gesture'] })
                                                : Effect.void;
                                            const { at } = first;
                                            const path = remaining.map(Struct.get('at'));
                                            const throughSource = pointing.from === undefined && policy.through === undefined && path.every(isSample);
                                            const canvas = yield* !isScopedReference(at) && (throughSource || Predicate.isNumber(at))
                                                ? sourceClient.pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeedNone, onSome: () => Effect.asSome(read(target)) })), Effect.map(Option.flatMap((held) => InterfaceIndex.region(held, at, first.windows))))
                                                : Effect.succeedNone;
                                            const pointer = Predicate.isNumber(at)
                                                ? canvas.pipe(
                                                      Option.map(Struct.get('center')),
                                                      Option.getOrElse(() => at),
                                                  )
                                                : at;
                                            const operation = throughSource ? Option.flatMap(canvas, ({ locator }) => Option.liftPredicate({ _tag, locator, input: { ...pointing, pointer, path } }, isPointerOperation)) : Option.none();
                                            const windows = Array.dedupe([...aims.flatMap(Struct.get('windows')), ...canvas.pipe(Option.flatMapNullishOr(Struct.get('window')), Option.toArray)]);
                                            return [...first.opening, entry({ _tag, ...pointing, pointer, path, ...(windows.length > 0 && { windows }) }, { operation })];
                                        }),
                                        press: ({ at, ...pressed }) =>
                                            isScopedReference(at)
                                                ? Effect.succeed([entry({ ...pressed, at })])
                                                : Effect.map(prepareTarget(at), ({ node, held, ref, opening }) => {
                                                      const implicit = pressed.action === undefined && pressed.from === undefined && policy.through === undefined;
                                                      const learned = implicit ? Option.flatMap(node, locate) : Option.none();
                                                      const passed = Option.flatMap(learned, (located) => held.map.route(located));
                                                      return [
                                                          ...opening,
                                                          entry(
                                                              { ...pressed, at: ref, ...Option.match(passed, { onNone: () => ({}), onSome: (from) => ({ from }) }) },
                                                              {
                                                                  proving: Option.map(learned, (found) => ({ at: found, from: Option.getOrElse(passed, () => 'accessibility' as const) })),
                                                                  operation: implicit && pressed.range === undefined ? Option.map(InterfaceIndex.route(held, ref), (locator) => ({ locator, ...Struct.pick(pressed, ['_tag', 'to']) })) : Option.none(),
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
                                const { index, operation, step } = Array.headNonEmpty(group);
                                const drawn: Option.Option<(typeof Action.Outcome.Type)['outcomes'][number]> = yield* Option.match(operation, {
                                    onNone: () => Effect.succeedNone,
                                    onSome: (payload) =>
                                        sourceClient.pipe(
                                            Effect.flatMap(Option.match({ onNone: () => (payload._tag === 'pointer' ? Effect.succeedNone : AutomationToolsError.of({ _tag: 'Unsupported', capability: 'linkedSource' }, target.row.name)), onSome: (from) => Effect.asSome(from.operate(payload)) })),
                                            Effect.match({ onSuccess: Option.map((route) => Result.succeed(Action.StepOutcome.make({ proof: 'accepted', ...(Action.Route.guards.source(route) && { route }) }))), onFailure: (error) => AutomationError.normalize(error).pipe(Result.fail, Option.some) }),
                                        ),
                                });
                                const pointed = step._tag === 'pointer' ? Option.filter(Option.fromUndefinedOr(step.windows), Array.isReadonlyArrayNonEmpty) : Option.none();
                                const captureWindows = Option.orElse(pointed, () => Option.map(View.front(state), (number) => [number] as const));
                                const source = recording ? Option.firstSomeOf([Option.map(captureWindows, (numbers): Capture['source'] => ({ _tag: 'windows', numbers })), Option.map(targetRef(step), (ref): Capture['source'] => ({ _tag: 'element', ref }))]) : Option.none();
                                const movie = UndefinedOr.map(into, (url) => View.movieAt(url, index));
                                const delivered = yield* Option.isNone(drawn)
                                    ? Effect.asSome(
                                          server.act({
                                              instance: live.instance,
                                              steps: Array.map(group, Struct.get('step')),
                                              ...policy,
                                              ...Option.match(source, { onNone: () => ({}), onSome: (from) => ({ record: { source: from, longestSide: Option.some(side), keyFrameLimit: Tools.frames, ...(movie !== undefined && { movie }) } }) }),
                                          }),
                                      )
                                    : Effect.succeedNone;
                                const outcomes = Option.match(delivered, { onNone: () => Option.toArray(drawn), onSome: Struct.get('outcomes') });
                                return { entries: group, outcomes, acted: delivered, recording: Option.all({ source, frames: delivered.pipe(Option.flatMapNullishOr(Struct.get('frames'))), state: Option.map(delivered, Struct.get('state')), before: Option.some(state), movies: Option.some(Array.fromNullishOr(movie)) }) };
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
        const observed = Chunk.toReadonlyArray(yield* Ref.get(seen)).toSorted((left, right) => left.sequence - right.sequence);
        const lifecycle = new Map(observed.flatMap(({ sequence, change }) => (InstanceEvent.fields.change.isAnyOf(['opened', 'closed', 'prompting'])(change) ? [[change.container, { sequence, change }] as const] : [])));
        const closed = lifecycle
            .values()
            .flatMap(({ sequence, change }) => (InstanceEvent.fields.change.guards.closed(change) ? [{ sequence, ref: change.container, facts: Array.fromNullishOr(change.front).map((front) => `front: ${front}`) }] : []))
            .toArray();
        const closedRefs = new Set(closed.map(Struct.get('ref')));
        yield* Array.isReadonlyArrayNonEmpty(closed)
            ? ServerHandle.use((handle) =>
                  handle.update(
                      InterfaceIndex.Last,
                      Option.map((held) => (held.instance === live.instance ? closed.reduce(InterfaceIndex.close, held) : held)),
                  ),
              )
            : Effect.void;
        const openedRefs = lifecycle
            .values()
            .filter(({ change }) => isOpening(change))
            .map(({ change }) => change.container)
            .toArray();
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
            Option.toArray(recording).map(({ frames, ...context }) => ({
                ...context,
                frames: Result.map(frames, (taken) => taken.map(({ markers = [], ...frame }) => ({ ...frame, markers: markers.map((marker) => (marker._tag === 'step' ? { ...marker, index: entries[marker.index]?.index ?? marker.index } : marker)) }))),
            })),
        );
        const recordings = yield* Effect.forEach(recorded, ({ source, frames, state: after, before }) =>
            Effect.map(View.emitFrames({ instance: live.instance, state: after, before }, source, Result.getOrElse(frames, Array.empty)), (images) => Result.map(frames, (taken) => taken.map((frame) => images.get(frame) ?? Struct.omit(frame, ['png'])))),
        );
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
            ...Array.match(recordings, { onEmpty: () => ({}), onNonEmpty: (taken) => ({ frames: Result.map(Result.all(taken), Array.flatten) }) }),
            movies: recorded.flatMap(({ frames, movies }) => Result.match(frames, { onFailure: Array.empty<URL>, onSuccess: Function.constant(movies) })),
            events: observed.map(Struct.get('change')),
            ...(yield* Target.condition(
                [live.instance],
                ran.some(({ outcome }) => Result.match(outcome, { onFailure: Function.constTrue, onSuccess: unanswered })),
            )),
        } satisfies Tool.Success<typeof Tools.act>;
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Act };
