import { Action } from '@rasm/macos-automation/action';
import type { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Array, Data, Effect, Equal, Function, HashSet, Match, Option, Predicate, Ref, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { View } from '#/handlers/view';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Current = Effect.Success<typeof Target.current>;
type Sample = (typeof Action.PointerInput.Type)['pointer'];
type Delivered = (typeof Action.Outcome.Type)['outcomes'][number];
type Contact = Data.TaggedEnum<{ Key: Pick<typeof Action.Step.cases.key.Type, 'key' | 'text'>; Button: { readonly button: NonNullable<(typeof Action.Step.cases.pointer.Type)['button']> }; Wheel: object }>;

// --- [MODELS] --------------------------------------------------------------------------

const Step = Tools.act.parametersSchema.fields.steps.value;
const Contact = Data.taggedEnum<Contact>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const targetRef = Action.Step.match({
    key: ({ at }) => Option.fromUndefinedOr(at),
    pointer: ({ pointer }) => Option.liftPredicate(pointer, Predicate.isNumber),
    press: ({ at }) => Option.some(at),
    hold: () => Option.none<number>(),
});
const edgeContact = Action.Step.matchOrElse(
    {
        key: (pressed) => Option.map(Option.fromUndefinedOr(pressed.edge), (side) => [side, Contact.Key(Struct.pick(pressed, ['key', 'text']))] as const),
        pointer: ({ edge, by, button = 'left' }) => Option.map(Option.fromUndefinedOr(edge), (side) => [side, by === undefined ? Contact.Button({ button }) : Contact.Wheel()] as const),
    },
    Option.none,
);
const isBatchable = Action.Step.match({
    hold: Function.constTrue,
    press: Function.constFalse,
    pointer: ({ button, by }) => button === 'none' && by === undefined,
    key: ({ key, text, modifiers }) => key !== 'return' && key !== 'enter' && key !== 'escape' && (text === undefined || !/[\r\n]/u.test(text)) && !modifiers.some((modifier) => modifier === 'command' || modifier === 'control'),
});
const locate = ({ element, containers }: Parameters<typeof InterfaceIndex.open>[1]) => (element._tag === 'control' ? Option.some({ container: Array.lastNonEmpty<{ readonly locator: string }>(containers).locator, control: element.locator }) : Option.none());
const place = (at: number | Sample, windows: readonly number[]) => ({ at, windows });
const ends = (outcome: Delivered) => Result.isFailure(outcome) || outcome.success.proof === 'exit' || outcome.success.proof === 'unanswered' || outcome.success.proof === 'skipped';
const read = Effect.fnUntraced(function* (target: Current) {
    const held = yield* InterfaceIndex.lastOf(target.live.instance);
    return yield* Option.match(held, { onNone: () => InterfaceIndex.read(target), onSome: (last) => Effect.succeed(last) });
});
const resolve = (target: Current, state: Instance['state'], { index, step }: { readonly index: number; readonly step: typeof Step.Type }) => {
    const { instance } = target.live;
    const plain = { index, opener: false, proving: Option.none<Omit<Parameters<InterfaceMap['prove']>[0], 'outcome'>>(), operation: Option.none<typeof InterfaceDescription.Operation.Type>() };
    const entry = (sent: typeof Action.Step.Type, stated: Partial<typeof plain> = {}) => ({ ...plain, ...stated, step: sent });
    const prepareTarget = Effect.fnUntraced(function* (at: number | string) {
        const node = yield* InterfaceIndex.reach(target, at);
        const held = yield* read(target);
        const openers = yield* Effect.fromResult(InterfaceIndex.open(held, node));
        const [ref, ...refs] = yield* Effect.forEach(Array.prepend(openers, node), (each) => InterfaceIndex.intern(instance, each), { concurrency: 'unbounded' });
        const opening = Array.zipWith(openers, refs, (opener, from) => entry(Action.Step.cases.press.make({ at: from }), { opener: true, proving: Option.map(locate(opener), (found) => ({ at: found, from: 'accessibility' as const })) }));
        return { node, held, ref, opening };
    });
    return Match.value(step).pipe(
        Match.tagsExhaustive({
            hold: (held) => Effect.succeed([entry(held)]),
            key: ({ at, ...keyed }) => UndefinedOr.match(at, { onUndefined: () => Effect.succeed([entry(keyed)]), onDefined: (aim) => Effect.map(prepareTarget(aim), ({ ref, opening }) => [...opening, entry({ ...keyed, at: ref })]) }),
            pointer: Effect.fnUntraced(function* ({ in: within, _tag, ...pointing }: Extract<typeof Step.Type, { readonly _tag: 'pointer' }>) {
                const point = yield* View.point(target, { state, within });
                const [first, ...rest] = yield* Effect.forEach(
                    Array.prepend(pointing.path ?? [], pointing.pointer),
                    (at) =>
                        Match.value(at).pipe(
                            Match.when(Predicate.or(Predicate.isNumber, Predicate.isString), (aim) => Effect.map(prepareTarget(aim), ({ ref, opening }) => ({ ...place(ref, []), opening }))),
                            Match.orElse(([x, y, ...pen]: Sample) =>
                                point([x, y]).pipe(
                                    Result.map((pixel) => ({ ...place([...pixel.at, ...pen], pixel.windows), opening: Array.empty<ReturnType<typeof entry>>() })),
                                    Effect.fromResult,
                                ),
                            ),
                        ),
                    { concurrency: 'unbounded' },
                );
                const held = yield* read(target);
                const regions = InterfaceIndex.list(held).flatMap(({ element }) => Option.toArray(Option.all({ ref: Option.some(element.ref), locator: InterfaceIndex.route(held, element.ref), frame: Option.fromUndefinedOr(element._tag === 'control' && element.kind === 'region' ? element.frame : undefined) })));
                const canvas = Array.findFirst(regions, ({ ref, frame: [[left, top], [width, height]] }) => (Predicate.isNumber(first.at) ? ref === first.at : first.at[0] >= left && first.at[0] < left + width && first.at[1] >= top && first.at[1] < top + height));
                const pointer = Option.match(canvas, { onNone: () => first.at, onSome: ({ frame: [[left, top], [width, height]] }): number | Sample => (Predicate.isNumber(first.at) ? [left + width / 2, top + height / 2] : first.at) });
                const path = rest.map((each) => each.at);
                const [refs, samples] = Array.partition(path, (each) => (Predicate.isNumber(each) ? Result.succeed(each) : Result.fail(each)));
                const windows = Array.dedupe([first, ...rest].flatMap((each) => each.windows));
                const operation =
                    Predicate.isNumber(pointer) || Array.isReadonlyArrayNonEmpty(refs)
                        ? Option.none()
                        : canvas.pipe(
                              Option.map(({ locator }) => ({ _tag, locator, input: { ...pointing, pointer, path: samples } })),
                              Option.filter(Schema.is(InterfaceDescription.Operation.cases.pointer)),
                          );
                return [...[first, ...rest].flatMap(({ opening }) => opening), entry({ _tag, ...pointing, pointer, path, ...(Array.isReadonlyArrayEmpty(windows) ? {} : { windows }) }, { operation })];
            }),
            press: Effect.fnUntraced(function* (pressed: Extract<typeof Step.Type, { readonly _tag: 'press' }>) {
                const { node, held, ref, opening } = yield* prepareTarget(pressed.at);
                const implicit = pressed.action === undefined;
                const learned = Option.filter(locate(node), () => implicit);
                const last = Option.flatMap(learned, (at) => held.map.route(at));
                const passed = Option.filter(last, Schema.is(Action.Step.cases.press.fields.from.schema));
                const to = Option.map(Option.liftPredicate(pressed.to, Schema.is(Element.Value)), (value) => ({ to: value }));
                return [
                    ...opening,
                    entry(
                        { ...pressed, at: ref, ...Option.match(passed, { onNone: () => ({}), onSome: (from) => ({ from }) }) },
                        {
                            proving: Option.map(learned, (found) => ({ at: found, from: Option.getOrElse(passed, () => 'accessibility' as const) })),
                            operation: implicit ? Option.map(InterfaceIndex.route(held, ref), (locator) => ({ _tag: pressed._tag, locator, ...Option.getOrUndefined(to) })) : Option.none(),
                        },
                    ),
                ];
            }),
        }),
    );
};
// --- [COMPOSITION] ---------------------------------------------------------------------

const Act = {
    run: Effect.fnUntraced(function* ({ steps, record = false, ...policy }: Tool.Parameters<typeof Tools.act>) {
        const target = yield* Target.current;
        const { live } = target;
        const [server, maps, { awaitRunning }, seen, side, linked] = yield* Effect.all([AutomationClient, InterfaceMap.Store, ToolCall, Ref.make(Array.empty<typeof Event.InstanceEvent.Type>()), View.Side, InterfaceIndex.Source]);
        yield* server.changes.pipe(
            Stream.filter(({ instance }) => instance === live.instance),
            Stream.runForEach((event) => Ref.update(seen, Array.append(event))),
            Effect.forkScoped({ startImmediately: true }),
        );
        const rounds = yield* Stream.runCollect(
            Stream.paginate(
                { state: live.state, rest: steps.map((step, index) => ({ index, step })) },
                Effect.fnUntraced(function* ({ state, rest }: { readonly state: Instance['state']; readonly rest: readonly Parameters<typeof resolve>[2][] }) {
                    const resolved = yield* Stream.fromIterable(rest).pipe(
                        Stream.mapAccumEffect(
                            () => HashSet.empty<Contact>(),
                            Effect.fnUntraced(function* (held, each) {
                                const outcome = yield* resolve(target, state, each).pipe(Effect.mapError(AutomationError.normalize), Effect.result);
                                const nextHeld = Result.isFailure(outcome)
                                    ? HashSet.empty<Contact>()
                                    : Array.reduce(outcome.success, held, (current, { step }) =>
                                          Option.match(edgeContact(step), {
                                              onNone: () => current,
                                              onSome: ([edge, contact]) => (edge === 'down' ? HashSet.add(current, contact) : HashSet.remove(current, contact)),
                                          }),
                                      );
                                return [nextHeld, [{ outcome, held: nextHeld }]] as const;
                            }),
                        ),
                        Stream.takeUntil(({ outcome, held }) => Result.isFailure(outcome) || outcome.success.some(({ operation }) => Option.isSome(operation)) || (HashSet.size(held) === 0 && !outcome.success.every(({ step }) => isBatchable(step)))),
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
                                const drawn = yield* Option.map(operation, (payload) =>
                                    linked(target.row).pipe(Effect.flatMap(Option.match({ onNone: () => AutomationToolsError.of({ _tag: 'Unsupported', capability: 'linkedSource' }, target.row.name), onSome: (from) => from.operate(payload) })), Effect.mapError(AutomationError.normalize), Effect.result),
                                ).pipe(Effect.transposeOption);
                                const source = Option.filter(Option.firstSomeOf([Option.map(View.front(state), (number): Capture['source'] => ({ _tag: 'windows', numbers: [number] })), Option.map(targetRef(step), (ref): Capture['source'] => ({ _tag: 'element', ref }))]), () => recording);
                                const delivered = yield* Effect.when(
                                    server.act({ instance: live.instance, steps: Array.map(group, (each) => each.step), ...policy, ...Option.match(source, { onNone: () => ({}), onSome: (from) => ({ record: { source: from, longestSide: Option.some(side), keyFrameLimit: Tools.frames } }) }) }),
                                    drawn.pipe(Option.match({ onNone: Function.constTrue, onSome: (answer) => Result.isFailure(answer) && step._tag === 'pointer' }), Effect.succeed),
                                );
                                const outcomes: readonly Delivered[] = Option.match(delivered, {
                                    onNone: () => Option.toArray(drawn).map(Result.map((route) => ({ proof: 'accepted' as const, ...(Action.Route.guards.source(route) ? { route } : {}), tried: [], popUps: [] }))),
                                    onSome: (held) => held.outcomes,
                                });
                                return { entries: group, outcomes, acted: delivered, recording: Option.all({ source, frames: delivered.pipe(Option.flatMapNullishOr(Struct.get('frames'))) }) };
                            }),
                        ),
                        Stream.takeUntil(({ outcomes }) => outcomes.some(ends)),
                        Stream.runCollect,
                    );
                    const unsent = Array.zipWith(left, Array.isReadonlyArrayEmpty(entries) ? refusals : [], (each, failure) => Result.fail({ ...each, failure }));
                    const last = Array.last(Array.getSomes(sent.map((each) => each.acted)));
                    const next = { state: Option.match(last, { onNone: () => state, onSome: (held) => held.state }), rest: left };
                    const more = Array.isReadonlyArrayNonEmpty(left) && Array.isReadonlyArrayEmpty(unsent) && !sent.some(({ outcomes }) => outcomes.some(ends)) ? Option.some(next) : Option.none();
                    const responding = Instance.State.matchOrElse(next.state, { running: ({ status }) => status._tag === 'responding' }, Function.constFalse);
                    if (Option.isSome(more) && responding) {
                        yield* InterfaceIndex.read(target).pipe(Effect.ignore);
                    }
                    return [[...sent.map((each) => Result.succeed(each)), ...unsent], more] as const;
                }),
            ),
        );
        const [runs, refused] = Array.partition(rounds, Function.identity);
        const ran = runs.flatMap(({ entries, outcomes }) =>
            Array.zipWith(entries, outcomes, (entry, outcome) => ({
                ...entry,
                outcome: Result.map(outcome, (step) => UndefinedOr.match(step.blockedBy, { onUndefined: () => step, onDefined: (blockedBy) => ({ ...step, blockedBy: entries[blockedBy]?.index ?? blockedBy }) })),
            })),
        );
        const acted = Array.getSomes(runs.map((each) => each.acted));
        const state = Option.match(Array.last(acted), { onNone: () => live.state, onSome: (held) => held.state });
        const answering = Instance.State.matchOrElse(state, { running: ({ status }) => status._tag === 'responding' }, Function.constFalse);
        yield* Effect.ignore(ran.some(({ outcome }) => Result.isSuccess(outcome)) && answering ? InterfaceIndex.read(target) : Effect.void);
        yield* maps.use(live, ({ prove }) => prove(ran.flatMap(({ proving, operation, outcome }) => (Option.isSome(operation) ? [] : Option.toArray(proving).map((held) => ({ ...held, outcome }))))));
        yield* awaitRunning;
        const recorded = runs.flatMap(({ entries, recording }) =>
            Option.match(recording, {
                onNone: Array.empty,
                onSome: ({ source, frames }) => [
                    {
                        source,
                        frames: Result.map(
                            frames,
                            Array.map(({ markers = [], ...frame }) => ({ ...frame, markers: markers.map((marker) => (marker._tag === 'step' ? { ...marker, index: entries[marker.index]?.index ?? marker.index } : marker)) })),
                        ),
                    },
                ],
            }),
        );
        yield* Effect.forEach(recorded, ({ source, frames }) => View.emitFrames({ instance: live.instance, state, before: live.state }, source, Result.getOrElse(frames, Array.empty)), { discard: true });
        const written = acted.flatMap(({ written: urls }) => Array.fromNullishOr(urls));
        return {
            steps: [...ran.map(({ index, opener, outcome }) => ({ index, opener, outcome })), ...refused.map(({ index, failure }) => ({ index, opener: false, outcome: Result.fail(failure) }))],
            state,
            ...Option.match(
                Array.findLast(acted, ({ diagnosis }) => Option.fromUndefinedOr(diagnosis)),
                { onNone: () => ({}), onSome: (diagnosis) => ({ diagnosis }) },
            ),
            ...Option.match(
                Array.findLast(acted, ({ pasteboard, pasteboardChange }) => pasteboard !== undefined || pasteboardChange !== undefined),
                { onNone: () => ({}), onSome: Struct.pick(['pasteboard', 'pasteboardChange']) },
            ),
            ...(Array.isReadonlyArrayEmpty(written) ? {} : { written: Result.map(Result.all(written), Array.flatten) }),
            released: acted.flatMap(Struct.get('released')),
            ...(Array.isReadonlyArrayEmpty(recorded) ? {} : { frames: Result.map(Result.all(recorded.map(Struct.get('frames'))), (taken) => taken.flat().map(Struct.omit(['png']))) }),
            events: yield* Ref.get(seen),
            ...(yield* Target.condition(
                [live.instance],
                ran.some(({ outcome }) => Result.isFailure(outcome) || outcome.success.proof === 'unanswered'),
            )),
        } satisfies Tool.Success<typeof Tools.act>;
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Act };
