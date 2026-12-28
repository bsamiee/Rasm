import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Chunk, Data, Effect, Equal, Function, HashSet, Match, Option, Order, Predicate, Ref, Result, Schema, Stream, Struct, Tuple, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import type { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { ShownImages } from '#/shown-images';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type ActParameters = Tool.Parameters<(typeof AutomationTools)['tools']['act']>;
type Step = typeof Action.Step.Type;
type Contact = Data.TaggedEnum<{ Key: Pick<typeof Action.Step.cases.key.Type, 'key' | 'text'>; Button: Required<Pick<typeof Action.Step.cases.pointer.Type, 'button'>>; Wheel: object }>;
interface Entry {
    readonly index: number;
    readonly opener: boolean;
    readonly step: Step;
    readonly routeProof: Option.Option<Omit<typeof InterfaceMap.Proof.Type, 'outcome'>>;
    readonly operation: Option.Option<typeof InterfaceDescription.Operation.Type>;
}
interface Pending {
    readonly index: number;
    readonly step: ActParameters['steps'][number];
}
interface Run extends Pick<ActParameters, 'through' | 'observe' | 'movie'>, Required<Pick<ActParameters, 'record'>>, Pick<(typeof AutomationTools.Limits)['Service'], 'longestSide' | 'keyFrames'> {
    readonly target: ApplicationInterface;
}

const Contact = Data.taggedEnum<Contact>();
const { source: Source } = Capture.fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDrawn = Schema.is(InterfaceDescription.Operation.cases.pointer);
const isReference = Schema.is(InterfaceQuery.ElementReference);
const isTarget = Schema.is(InterfaceQuery.Target);
const isSample = Schema.is(Action.PointerInput.fields.pointer);
const toEntry = (index: number, step: Step, fields: Partial<Entry> = {}): Entry => ({ index, step, opener: false, routeProof: Option.none(), operation: Option.none(), ...fields });
const targetOf = Action.Step.match({ key: ({ at }) => Option.fromUndefinedOr(at), pointer: ({ pointer }) => Option.liftPredicate(pointer, isTarget), press: ({ at }) => Option.some(at), hold: () => Option.none<never>() });
const refOf = (step: Step) => Option.filter(targetOf(step), Predicate.isNumber);
const isUnanswered = ({ proof, inputDelivery }: typeof Action.StepOutcome.Type) => proof === 'unanswered' || (proof === 'posted' && inputDelivery?.uncertain === true);
const isEnding = ({ outcomes, reply }: { readonly outcomes: (typeof Action.Outcome.Type)['outcomes']; readonly reply: Option.Option<typeof Action.Outcome.Type> }) => Option.exists(reply, ({ state }) => state._tag === 'exited') || outcomes.some(Result.match({ onFailure: Function.constTrue, onSuccess: (step) => step.proof === 'exit' || step.proof === 'skipped' || isUnanswered(step) }));
const isContainerChange = InstanceEvent.fields.change.isAnyOf(['opened', 'closed', 'prompting']);

// --- [BATCHES]

const OpeningInput = { key: Schema.is(Shortcut.KeyName.pick(['return', 'enter', 'escape'])), modifier: Schema.is(Shortcut.Modifier.pick(['command', 'control'])), text: /[\n\r]/v };
const mayOpen = Action.Step.match({ hold: Function.constFalse, press: Function.constTrue, pointer: ({ button, by }) => button !== 'none' || by !== undefined, key: ({ key, text = '', modifiers }) => OpeningInput.key(key) || OpeningInput.text.test(text) || modifiers.some(OpeningInput.modifier) });
const isAddress = Predicate.or(Predicate.isNumber, Predicate.isString);
const needsOutline = Match.typeTags<Pending['step']>()({
    hold: Function.constFalse,
    key: ({ at }) => isAddress(at),
    pointer: ({ pointer, path, in: container }) => !isReference(pointer) || container !== undefined || path?.some(isAddress) === true,
    press: ({ at }) => isAddress(at),
});
const contactOf = Action.Step.matchOrElse({ key: ({ edge, ...fields }) => ({ edge, contact: Contact.Key(Struct.pick(fields, ['key', 'text'])) }), pointer: ({ edge, by, button = 'left' }) => ({ edge, contact: by === undefined ? Contact.Button({ button }) : Contact.Wheel() }) }, () => ({ edge: undefined }));

// --- [RESOLVING]

const resolvePress = Effect.fnUntraced(function* ({ target, through }: Run, index: number, { at, ...fields }: Omit<Extract<Pending['step'], { readonly _tag: 'press' }>, 'at' | '_tag'> & { readonly at: number | string }) {
    const resolution = yield* target.resolveOrRef(at);
    const outline = yield* target.currentOrRead();
    const planned = yield* outline.press(Result.merge(resolution), { ...fields, through, intern: (locators) => target.intern(locators) });
    const entries = Array.map(planned, ({ step, proving, operation }, position): Entry => ({ index, step, operation, routeProof: proving, opener: position < planned.length - 1 }));
    return { ref: Array.lastNonEmpty(planned).ref, entries, opening: Array.initNonEmpty(entries) };
});

const resolvePointer = Effect.fnUntraced(function* (run: Run, state: Instance['state'], index: number, { in: container, space, _tag, ...fields }: Extract<Pending['step'], { readonly _tag: 'pointer' }>) {
    const { target, through } = run;
    const toScreenPoint = yield* Effect.cached(target.screenPointOf({ state, container, space }));
    const resolvePosition = Match.type<typeof fields.pointer>().pipe(
        Match.when(isAddress, (address) => Effect.map(resolvePress(run, index, { at: address }), ({ ref, opening }) => ({ at: ref, windows: [], opening }))),
        Match.when(isReference, (reference) => Effect.succeed({ at: reference, windows: [], opening: [] })),
        Match.orElse((sample) =>
            toScreenPoint.pipe(
                Effect.flatMap((point) => Effect.fromResult(point(Tuple.pick(sample, [0, 1])))),
                Effect.map(({ point: [x, y], windows }) => ({ at: Tuple.evolve(sample, [Function.constant(x), Function.constant(y)]), windows, opening: [] })),
            ),
        ),
    );
    const positions = yield* Effect.forEach(Array.prepend(fields.path ?? [], fields.pointer), resolvePosition);
    const [first, ...rest] = positions;
    const opened = new Set(first.opening.map(({ step }) => refOf(step)).flatMap(Option.toArray));
    yield* rest.some(({ opening }) => opening.some(({ step }) => !Option.exists(refOf(step), (ref) => opened.has(ref)))) ? AutomationError.of({ _tag: 'notOpen' }, 'pointer path', { values: ['open the waypoint’s container before starting the gesture'] }) : Effect.void;
    const { at } = first;
    const path = rest.map(Struct.get('at'));
    const isDrawable = fields.from === undefined && through === undefined && path.every(isSample);
    const isCanvas = !isReference(at) && (isDrawable || Predicate.isNumber(at)) && Option.isSome(yield* target.source);
    const canvas = isCanvas ? (yield* target.currentOrRead()).region(at, first.windows) : Option.none();
    const pointer = Predicate.isNumber(at) ? Option.match(canvas, { onNone: () => at, onSome: Struct.get('center') }) : at;
    const operation = Option.flatMap(isDrawable ? canvas : Option.none(), ({ locator }) => Option.liftPredicate({ _tag, locator, input: { ...fields, pointer, path } }, isDrawn));
    const windows = Array.dedupe([...positions.flatMap(Struct.get('windows')), ...Option.toArray(canvas).flatMap(({ window }) => Array.fromNullishOr(window))]);
    return [...first.opening, toEntry(index, { _tag, ...fields, pointer, path, ...(Array.isReadonlyArrayNonEmpty(windows) && { windows }) }, { operation })];
});
const resolveKey = Effect.fnUntraced(function* (run: Run, index: number, { at, ...fields }: Extract<Pending['step'], { readonly _tag: 'key' }>) {
    const { ref, opening } = yield* isAddress(at) ? resolvePress(run, index, { at }) : Effect.succeed({ ref: at, opening: [] });
    return [...opening, toEntry(index, { ...fields, ...(ref !== undefined && { at: ref }) })];
});
const resolveBatch = Effect.fnUntraced(function* (run: Run, state: Instance['state'], rest: readonly Pending[]) {
    const steps = yield* Stream.fromIterable(rest).pipe(
        Stream.mapAccumEffect(
            () => HashSet.empty<Contact>(),
            (pressed, { index, step }) =>
                Match.valueTags(step, {
                    hold: (fields) => Effect.succeed([toEntry(index, fields)]),
                    key: (fields) => resolveKey(run, index, fields),
                    pointer: (fields) => resolvePointer(run, state, index, fields),
                    press: ({ at, ...fields }) => (isReference(at) ? Effect.succeed([toEntry(index, { ...fields, at })]) : Effect.map(resolvePress(run, index, { ...fields, at }), Struct.get('entries'))),
                }).pipe(
                    AutomationError.toResult,
                    Effect.map((resolved) => {
                        const contacts = Array.getSuccesses([resolved])
                            .flat()
                            .map((entry) => contactOf(entry.step));
                        const touched = contacts.reduce((down, each) => (each.edge === undefined ? down : { down: HashSet.add(down, each.contact), up: HashSet.remove(down, each.contact) }[each.edge]), Result.isSuccess(resolved) ? pressed : HashSet.empty<Contact>());
                        const isLast = Result.match(resolved, { onFailure: Function.constTrue, onSuccess: Array.some((entry) => Option.isSome(entry.operation) || (HashSet.isEmpty(touched) && mayOpen(entry.step))) });
                        return [touched, [{ resolved, isLast }]] as const;
                    }),
                ),
        ),
        Stream.takeUntil(Struct.get('isLast')),
        Stream.runCollect,
    );
    return Array.partition(steps, Struct.get('resolved'));
});

// --- [SENDING]

const operateSource = Effect.fnUntraced(function* ({ target }: Run, operation: typeof InterfaceDescription.Operation.Type) {
    const linked = yield* target.source;
    const missing = operation._tag === 'pointer' ? Effect.succeedNone : AutomationToolsError.of({ _tag: 'Unsupported', capability: 'linkedSource' }, target.application.name);
    const route = yield* Option.match(linked, { onNone: () => missing, onSome: ({ operate }) => Effect.asSome(operate(operation)) });
    return Option.map(route, (sourceRoute) => Action.StepOutcome.make({ proof: 'accepted', ...(Action.Route.guards.source(sourceRoute) && { route: sourceRoute }) }));
});
const recordingSource = (state: Instance['state'], entries: readonly Entry[]) => {
    const windows = Array.dedupe(entries.flatMap(({ step }) => (step._tag === 'pointer' ? (step.windows ?? []) : [])));
    const targets = Array.getSomes(entries.map(({ step }) => targetOf(step)));
    const subject = Option.firstSomeOf([Option.liftPredicate(windows, Array.isArrayNonEmpty), Array.findFirst(targets, isReference), Option.map(Instance.frontWindow(state), ({ number }) => Array.of(number)), Array.head(targets)]);
    return Option.map(subject, (value) => (isTarget(value) ? Source.cases.element.make({ ref: value }) : Source.cases.windows.make({ numbers: value })));
};
const send = Effect.fnUntraced(function* (run: Run, state: Instance['state'], entries: Array.NonEmptyReadonlyArray<Entry>) {
    const { target, longestSide, keyFrames } = run;
    const { index, operation } = Array.headNonEmpty(entries);
    const sourceOutcome = yield* Option.match(operation, { onNone: () => Effect.succeedNone, onSome: (each) => operateSource(run, each) }).pipe(
        AutomationError.toResult,
        Effect.map(Result.match({ onFailure: (error): Option.Option<(typeof Action.Outcome.Type)['outcomes'][number]> => error.pipe(Result.fail, Option.some), onSuccess: Option.map(Result.succeed) })),
    );
    const linked = Option.isSome(sourceOutcome);
    const source = run.record && !linked ? recordingSource(state, entries) : Option.none();
    const movie = Option.isSome(source) ? UndefinedOr.map(run.movie, (url) => ShownImages.movieUrl(url, index)) : undefined;
    const record = Option.map(source, (recorded) => ({ source: recorded, longestSide: Option.some(longestSide), keyFrameLimit: keyFrames, ...(movie !== undefined && { movie }) }));
    const request = AutomationClient.use((client) => client.act({ instance: target.watched.instance, steps: Array.map(entries, Struct.get('step')), ...Struct.pick(run, ['through', 'observe']), ...record.pipe(Option.bindTo('record'), Option.getOrUndefined) }));
    const reply = yield* linked ? Effect.succeedNone : Effect.asSome(request);
    const recorded = Option.all({ source, frames: Option.flatMapNullishOr(reply, Struct.get('frames')), after: Option.map(reply, Struct.get('state')) });
    const captured = Option.exists(recorded, ({ frames }) => Result.isSuccess(frames) && Array.isReadonlyArrayNonEmpty(frames.success));
    const nativeGap = Option.isNone(source) ? 'noSource' : 'noFrames';
    const reason = linked ? 'linkedSource' : nativeGap;
    const gap = run.record && !captured ? Option.some({ steps: Array.dedupe(entries.map(Struct.get('index'))), reason } as const) : Option.none();
    const outcomes = Option.match(reply, {
        onNone: () => Option.toArray(sourceOutcome),
        onSome: (native) => entries.map((entry, position) => native.outcomes[position] ?? Result.fail(AutomationError.of({ _tag: 'invalidReply' }, `step ${entry.index}`))),
    });
    return { entries, reply, before: state, outcomes, recorded: Option.map(recorded, Struct.assign({ movies: captured ? Array.fromNullishOr(movie) : [] })), gap };
});

const runBatch = Effect.fnUntraced(function* (run: Run, { state, rest }: { readonly state: Instance['state']; readonly rest: readonly Pending[] }) {
    const [resolved, refusals] = yield* resolveBatch(run, state, rest);
    const left = Array.drop(rest, resolved.length);
    const entries = Array.dedupeWith(resolved.flat(), (each, other) => each.opener && other.opener && Equal.equals(each.step, other.step));
    const groups = Array.isReadonlyArrayNonEmpty(entries) ? Array.groupWith(entries, (each, next) => Option.isNone(each.operation) && Option.isNone(next.operation)) : [];
    const deliveries = yield* Stream.fromIterable(groups).pipe(
        Stream.mapAccumEffect(() => state, (before, group) => send(run, before, group).pipe(Effect.map((delivery) => [Option.match(delivery.reply, { onNone: () => before, onSome: Struct.get('state') }), [delivery]] as const))),
        Stream.takeUntil(isEnding),
        Stream.runCollect,
    );
    const failedSteps = Array.isReadonlyArrayEmpty(entries) ? Array.zipWith(left, refusals, ({ index }, failure) => ({ index, opener: false, outcome: Result.fail(failure) })) : [];
    const after = Option.match(
        Array.findLast(deliveries, ({ reply }) => reply),
        { onNone: () => state, onSome: Struct.get('state') },
    );
    const continues = Array.isReadonlyArrayNonEmpty(left) && Array.isReadonlyArrayEmpty(failedSteps) && !Option.exists(Array.last(deliveries), isEnding);
    const unreadable = yield* continues && left.some(({ step }) => needsOutline(step)) && Target.isResponding(after) ? run.target.read().pipe(AutomationError.toResult, Effect.map(Result.getFailure)) : Effect.succeedNone;
    return [[{ deliveries, failedSteps, unreadable }], continues ? Option.some({ state: after, rest: left }) : Option.none()] as const;
});

// --- [REFRESHING]

const refresh = Effect.fnUntraced(function* (target: ApplicationInterface, state: Instance['state'], succeeded: readonly Step[], observed: readonly InstanceEvent[]) {
    const lifecycle = new Map(observed.flatMap(({ sequence, change }) => (isContainerChange(change) ? [[change.container, { sequence, change }] as const] : []))).values().toArray();
    const [closed, opened] = Array.partition(lifecycle, ({ sequence, change }) => (change._tag === 'closed' ? Result.succeed({ sequence, ref: change.container, facts: Array.fromNullishOr(change.front).map((front) => `front: ${front}`) }) : Result.fail(change.container)));
    const closedRefs = new Set(closed.map(Struct.get('ref')));
    yield* Array.isReadonlyArrayNonEmpty(closed) ? target.update((outline) => closed.reduce((next, each) => next.close(each), outline)) : Effect.void;
    const last = yield* target.current();
    const containers = Option.all(
        succeeded.map((step) =>
            Option.gen(function* () {
                const node = yield* (yield* last).get(yield* refOf(step));
                const { kind, ref } = Array.lastNonEmpty(node.containers);
                return yield* InterfaceOutline.Kinds.isTransient(kind) ? Option.none() : Option.some(ref);
            }),
        ),
    );
    const touched = Option.map(containers, (refs) => refs.filter((ref) => !closedRefs.has(ref)));
    const fallback = Array.isReadonlyArrayNonEmpty(lifecycle) ? Option.some(Array.empty<number>()) : Option.none();
    const refs = Option.map(Option.firstSomeOf([touched, fallback]), (remaining) => Array.dedupe([...opened, ...remaining]));
    const reads = yield* Target.isResponding(state) && Array.isReadonlyArrayNonEmpty(succeeded) ? Option.match(refs, {
        onNone: () => target.read().pipe(AutomationError.toResult, Effect.map(Array.of)),
        onSome: Effect.forEach((ref) => target.read({ _tag: 'container', ref }).pipe(AutomationError.toResult), { concurrency: 'unbounded' }),
    }) : Effect.succeed([]);
    return Array.getFailures(reads);
});

const act = Effect.fnUntraced(function* ({ steps, record = false, ...options }: ActParameters) {
    const { current, hostState } = yield* Target;
    const target = yield* current;
    const { watched } = target;
    const [client, maps, { awaitRunning, progress }, events, limits] = yield* Effect.all([AutomationClient, InterfaceMaps, ToolCall, Ref.make(Chunk.empty<InstanceEvent>()), AutomationTools.Limits]);
    const run: Run = { ...options, ...Struct.pick(limits, ['longestSide', 'keyFrames']), target, record: record || options.movie !== undefined };
    yield* client.events.pipe(
        Stream.filter(({ instance }) => instance === watched.instance),
        Stream.runForEach((event) => Ref.update(events, Chunk.append(event))),
        Effect.forkScoped({ startImmediately: true }),
    );
    const total = steps.length;
    const batches = yield* Stream.runCollect(
        Stream.paginate({ state: watched.state, rest: steps.map((step, index): Pending => ({ index, step })) }, (batch) => {
            const done = total - batch.rest.length;
            return Effect.andThen(progress({ progress: done, total, message: `step ${done + 1} of ${total}` }), runBatch(run, batch));
        }),
    );
    const deliveries = batches.flatMap(Struct.get('deliveries'));
    const toStepIndex = (entries: readonly Entry[]) => (position: number) => entries[position]?.index ?? position;
    const results = deliveries.flatMap(({ entries, outcomes }) => Array.zipWith(entries, outcomes, (entry, outcome) => ({ ...entry, outcome: Result.map(outcome, (step) => (step.blockedBy === undefined ? step : { ...step, blockedBy: toStepIndex(entries)(step.blockedBy) })) })));
    const replies = deliveries.flatMap(({ reply }) => Option.toArray(reply));
    const state = Option.match(Array.last(replies), { onNone: () => watched.state, onSome: Struct.get('state') });
    const observed = Array.sortWith(Chunk.toReadonlyArray(yield* Ref.get(events)), Struct.get('sequence'), Order.Number);
    const unreadableControls = yield* refresh(target, state, results.filter(({ outcome }) => Result.isSuccess(outcome) && outcome.success.proof !== 'skipped').map(Struct.get('step')), observed);
    const proofs = results.flatMap(({ routeProof, operation, outcome }) => (Option.isSome(operation) ? [] : Option.toArray(routeProof).map((proof) => ({ ...proof, outcome }))));
    yield* Array.isReadonlyArrayNonEmpty(proofs) ? maps.use(watched, ({ update }) => update((map) => proofs.reduce((proven, proof) => proven.recordRoute(proof), map))) : Effect.void;
    yield* awaitRunning;

    // --- [RESULTS]

    const recordings = deliveries.flatMap(({ entries, before, recorded }) => Option.toArray(recorded).map((recording) => ({ ...recording, entries, before })));
    const [readableRecordings, unreadableFrames] = Array.partition(recordings, ({ frames, entries, ...recording }) =>
        Result.map(frames, (listed) => ({ ...recording, frames: listed.map(({ markers = [], ...frame }) => ({ ...frame, markers: markers.map((marker) => (marker._tag === 'step' ? { ...marker, index: toStepIndex(entries)(marker.index) } : marker)) })) })),
    );
    const images = yield* Effect.forEach(readableRecordings, ({ source, frames, before, after }) => ShownImages.show(source, frames.map(Result.succeed), { instance: watched.instance, state: after, before }));
    const [writtenFiles, unreadableFiles] = Array.partition(
        replies.flatMap((reply) => Array.fromNullishOr(reply.written)),
        Function.identity,
    );
    return {
        steps: [...results.map(Struct.pick(['index', 'opener', 'outcome'])), ...batches.flatMap(Struct.get('failedSteps'))],
        state,
        ...Option.match(
            Array.findLast(replies, ({ diagnosis }) => diagnosis !== undefined),
            { onNone: () => ({}), onSome: Struct.pick(['diagnosis']) },
        ),
        ...Option.match(
            Array.findLast(replies, ({ pasteboard, pasteboardChange }) => pasteboard !== undefined || pasteboardChange !== undefined),
            { onNone: () => ({}), onSome: Struct.pick(['pasteboard', 'pasteboardChange']) },
        ),
        ...(Array.isReadonlyArrayNonEmpty(writtenFiles) && { written: writtenFiles.flat() }),
        frames: Array.getSuccesses(images.flat()),
        unreadable: [...unreadableFiles, ...unreadableFrames, ...Array.getSomes(batches.map(Struct.get('unreadable'))), ...unreadableControls],
        released: replies.flatMap(Struct.get('released')),
        movies: readableRecordings.flatMap(Struct.get('movies')),
        recordingGaps: Array.getSomes(deliveries.map(Struct.get('gap'))),
        events: observed.map(Struct.get('change')),
        ...(yield* hostState(
            [watched.instance],
            results.some(({ outcome }) => Result.match(outcome, { onFailure: Function.constTrue, onSuccess: isUnanswered })),
        )),
    } satisfies Tool.Success<(typeof AutomationTools)['tools']['act']>;
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { act };
