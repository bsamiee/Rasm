import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Chunk, Data, Effect, Equal, Function, HashMap, Match, Option, Order, Predicate, Ref, Result, Schema, Stream, Struct, Tuple, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { references } from '#/references';
import { ShownImages } from '#/shown-images';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [VALUES] --------------------------------------------------------------------------

const OpeningInput = { key: Schema.is(Shortcut.KeyName.pick(['return', 'enter', 'escape'])), modifier: Schema.is(Shortcut.Modifier.pick(['command', 'control'])), text: /[\n\r]/v };

// --- [TYPES] ---------------------------------------------------------------------------

type ActParameters = Tool.Parameters<(typeof AutomationTools)['tools']['act']>;
type Pending = ActParameters['steps'][number];
type Step = typeof Action.Step.Type;

interface Entry {
    readonly index: number;
    readonly opener: boolean;
    readonly step: Step;
    readonly routeProof: Option.Option<Pick<typeof InterfaceMap.Proof.Type, 'address'> & Pick<InterfaceMap, 'build'>>;
    readonly operation: Option.Option<typeof InterfaceDescription.Operation.Type>;
}

interface Run extends Required<Pick<ActParameters, 'record'>>, Pick<ActParameters, 'steps' | 'through' | 'observe' | 'movie'>, Pick<(typeof AutomationTools.Limits)['Service'], 'longestSide' | 'keyFrames'> {
    readonly target: ApplicationInterface;
    readonly lastOutline: number;
}

type Contact = Data.TaggedEnum<{ Key: { readonly key: typeof Action.Step.cases.key.fields.key.schema.Type }; Button: Required<Pick<typeof Action.Step.cases.pointer.Type, 'button'>>; Wheel: { readonly horizontal: number; readonly vertical: number; readonly unit: 'pixel' | 'line' }; Hover: object }>;
const Contact = Data.taggedEnum<Contact>();

const { source: Source } = Capture.fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAddress = Predicate.or(Predicate.isNumber, Predicate.isString);
const isReference = Schema.is(InterfaceQuery.ElementReference);
const isTarget = Schema.is(InterfaceQuery.Target);
const targetOf = Action.Step.match({ key: ({ at }) => Option.fromUndefinedOr(at), pointer: ({ pointer }) => Option.liftPredicate(pointer, isTarget), press: ({ at }) => Option.some(at), hold: () => Option.none<never>() });
const refOf = (step: Step) => Option.filter(targetOf(step), Predicate.isNumber);
const isUnanswered = ({ proof, inputDelivery }: typeof Action.StepOutcome.Type) => proof === 'unanswered' || (proof === 'posted' && inputDelivery?.uncertain === true);

// --- [CONTACTS]

const contactOf = Match.typeTags<Pending, Option.Option<Contact>>()({
    hold: Option.none,
    press: Option.none,
    key: ({ edge, key, text }) => (edge === undefined ? Option.none() : Option.map(Option.fromUndefinedOr(key ?? text), (value) => Contact.Key({ key: Predicate.isString(value) ? value.normalize('NFC') : value }))),
    pointer: ({ edge, by, unit = 'pixel', button = 'left', modifiers }) => {
        const contact = by === undefined ? Contact.Button({ button }) : Contact.Wheel({ horizontal: by[0], vertical: by[1], unit });
        const isPhased = by === undefined ? button !== 'none' : unit === 'pixel';
        return edge === undefined || (edge === 'down' && !isPhased && modifiers.length === 0) ? Option.none() : Option.some(by === undefined && button === 'none' ? Contact.Hover() : contact);
    },
});

const isPixelWheel = (contact: Contact) => contact._tag === 'Wheel' && contact.unit === 'pixel';

const heldBy = (held: HashMap.HashMap<Contact, Entry>, contact: Contact, isLift: boolean) =>
    HashMap.get(held, contact).pipe(
        Option.map((entry) => [contact, entry] as const),
        Option.orElse(() => {
            const wheels = isLift && isPixelWheel(contact) ? HashMap.toEntries(held).filter(([each]) => isPixelWheel(each)) : [];
            return Predicate.isTupleOf(wheels, 1) ? Option.some(wheels[0]) : Option.none();
        }),
    );

// --- [RESOLUTION]

const isCopied = Schema.is(Schema.Union([Schema.String, Action.Copied]));
const isDrawn = Schema.is(InterfaceDescription.Operation.cases.pointer);
const isSample = Schema.is(Action.PointerInput.fields.pointer);
const toEntry = (index: number, step: Step, fields: Partial<Entry> = {}): Entry => ({ index, step, opener: false, routeProof: Option.none(), operation: Option.none(), ...fields });
const mayOpen = Action.Step.match({ hold: Function.constFalse, press: Function.constTrue, pointer: ({ button, by, edge }) => button !== 'none' || by !== undefined || edge === 'up', key: ({ key, text = '', modifiers }) => OpeningInput.key(key) || OpeningInput.text.test(text) || modifiers.some(OpeningInput.modifier) });
const addressesOf = Match.typeTags<Pending | Step, readonly (Extract<Pending, { readonly _tag: 'pointer' }>['pointer'] | undefined)[]>()({ hold: () => [], key: ({ at }) => [at], pointer: ({ pointer, path = [] }) => [pointer, ...path], press: ({ at }) => [at] });
const refused = (index: number, reason: string) => AutomationError.of({ _tag: 'reported', code: 'refused' }, `step ${index}`, { values: [reason] });

const resolvePress = Effect.fnUntraced(function* ({ target, through }: Run, index: number, { at, ...fields }: Omit<Extract<Pending, { readonly _tag: 'press' }>, 'at' | '_tag'> & { readonly at: number | string }) {
    const address = Predicate.isNumber(at) ? yield* target.reference(at) : at;
    const assign = (ref: number) => (isCopied(fields.to) && fields.range === undefined && fields.action === undefined ? Effect.succeed({ ref, entries: [toEntry(index, { _tag: 'press', ...fields, at: ref })], opening: Array.empty<Entry>() }) : Effect.fail(AutomationError.of({ _tag: 'notOpen' }, `reference ${at}`)));
    const press = Effect.fnUntraced(function* (control: number | string) {
        const resolution = yield* target.resolveOrRef(control);
        const outline = yield* target.currentOrRead();
        const planned = yield* outline.press(Result.merge(resolution), { ...fields, through, intern: (locators) => target.intern(locators) });
        const { build } = outline.map;
        const entries = Array.map(planned, ({ step, proving, operation }, position): Entry => ({ index, step, operation, routeProof: Option.map(proving, Struct.assign({ build })), opener: position < planned.length - 1 }));
        return { ref: Array.lastNonEmpty(planned).ref, entries, opening: Array.initNonEmpty(entries) };
    });
    return yield* Predicate.isObjectKeyword(address) ? assign(address.clipboard) : press(address);
});

const resolvePointer = Effect.fnUntraced(function* (run: Run, state: Instance['state'], index: number, { in: container, space, _tag, ...fields }: Extract<Pending, { readonly _tag: 'pointer' }>, lifted: Option.Option<Entry>) {
    const { target, through } = run;
    const toScreenPoint = yield* Effect.cached(target.screenPointOf({ state, container, space }));
    const pressed = Option.flatMap(lifted, ({ index: from, step }) => Option.map(Option.liftPredicate(step, Action.Step.guards.pointer), ({ pointer, path = [], windows = [] }) => ({ windows, targets: new Map(Array.zip(addressesOf(Array.getUnsafe(run.steps, from)), [pointer, ...path])) })));
    const lift = Effect.fnUntraced(function* (address: number | string) {
        const resolved = Predicate.isNumber(address) ? yield* target.element(address) : address;
        const original = Option.flatMap(pressed, ({ targets, windows }) => Option.map(Option.fromUndefinedOr(targets.get(address)), (at) => ({ at, windows, opening: [] })));
        return Option.isSome(original) ? original.value : { at: Predicate.isNumber(resolved) ? resolved : (yield* target.resolveVisible(resolved)).node.element.ref, windows: [], opening: [] };
    });
    const resolvePosition = Match.type<typeof fields.pointer>().pipe(
        Match.when(isAddress, (address) => (Option.isSome(lifted) ? lift(address) : Effect.map(resolvePress(run, index, { at: address }), ({ ref, opening }) => ({ at: ref, windows: [], opening })))),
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
    const isDrawable = Option.isNone(lifted) && fields.from === undefined && through === undefined && path.every(isSample);
    const isCanvas = !isReference(at) && (isDrawable || Predicate.isNumber(at)) && Option.isSome(yield* target.source);
    const canvas = isCanvas ? (yield* target.currentOrRead()).region(at, first.windows) : Option.none();
    const pointer = Predicate.isNumber(at) ? Option.match(canvas, { onNone: () => at, onSome: Struct.get('center') }) : at;
    const operation = Option.flatMap(isDrawable ? canvas : Option.none(), ({ locator }) => Option.liftPredicate({ _tag, locator, input: { ...fields, pointer, path } }, isDrawn));
    const windows = Array.dedupe([...positions.flatMap(Struct.get('windows')), ...Option.toArray(canvas).flatMap(({ window }) => Array.fromNullishOr(window))]);
    return [...first.opening, toEntry(index, { _tag, ...fields, pointer, path, ...(Array.isReadonlyArrayNonEmpty(windows) && { windows }) }, { operation })];
});

const resolveKey = Effect.fnUntraced(function* (run: Run, index: number, { at, ...fields }: Extract<Pending, { readonly _tag: 'key' }>, lifted: Option.Option<Entry>) {
    const keyTarget = Option.isSome(lifted) && Predicate.isNumber(at) ? yield* run.target.element(at) : at;
    const isHeld = Option.exists(lifted, ({ index: from, step }) => keyTarget === undefined || [...addressesOf(Array.getUnsafe(run.steps, from)), ...addressesOf(step)].some(Equal.equals(keyTarget)));
    yield* Option.isSome(lifted) && !isHeld ? refused(index, 'changes the target of a held key') : Effect.void;
    const { ref, opening } = yield* !isHeld && isAddress(at) ? resolvePress(run, index, { at }) : Effect.succeed({ ref: !isHeld && isReference(at) ? at : undefined, opening: [] });
    return [...opening, toEntry(index, { ...fields, ...(ref !== undefined && { at: ref }) })];
});

const resolveBatch = Effect.fnUntraced(function* (run: Run, state: Instance['state'], start: number) {
    const steps = Stream.paginate({ index: start, held: HashMap.empty<Contact, Entry>(), from: start }, ({ index, held, from }) => {
        const input = Array.getUnsafe(run.steps, index);
        const isHolding = HashMap.size(held) > 0;
        const contact = contactOf(input);
        const isLift = 'edge' in input && input.edge === 'up';
        const pair = Option.flatMap(contact, (each) => heldBy(held, each, isLift));
        const lifted = isLift ? Option.map(pair, ([, entry]) => entry) : Option.none();
        const entriesOf = Match.valueTags(input, {
            hold: (fields) => Effect.succeed([toEntry(index, fields)]),
            key: (fields) => resolveKey(run, index, fields, lifted),
            pointer: (fields) => resolvePointer(run, state, index, fields, lifted),
            press: ({ at, ...fields }) => (isReference(at) ? Effect.succeed([toEntry(index, { ...fields, at })]) : Effect.map(resolvePress(run, index, { ...fields, at }), Struct.get('entries'))),
        });
        return (Option.isSome(pair) && !isLift ? Effect.fail(refused(index, 'repeats a held input')) : entriesOf).pipe(
            Effect.filterOrFail(
                (entries) => !isHolding || entries.every(({ operation }) => !Option.exists(operation, ({ _tag }) => _tag === 'press')),
                () => refused(index, 'needs a linked press during a held input'),
            ),
            AutomationError.toResult,
            Effect.map((resolved) => {
                const next = Option.flatMap(Result.getSuccess(resolved), (entries) => {
                    const now = isLift ? Option.match(pair, { onNone: () => held, onSome: ([each]) => HashMap.remove(held, each) }) : Option.match(contact, { onNone: () => held, onSome: (each) => HashMap.set(held, each, Array.getUnsafe(entries, entries.length - 1)) });
                    const isSettled = HashMap.isEmpty(now);
                    const stops = index + 1 === run.steps.length || (isSettled && entries.some(({ operation, step }) => Option.isSome(operation) || mayOpen(step)));
                    return stops ? Option.none() : Option.some({ index: index + 1, held: now, from: isSettled ? index + 1 : from });
                });
                const native = isHolding
                    ? Result.map(
                          resolved,
                          Array.map((entry): Entry => ({ ...entry, operation: Option.none() })),
                      )
                    : resolved;
                return [[Result.mapError(native, (failure) => ({ index, from, failure }))], next] as const;
            }),
        );
    });
    return Array.partition(yield* Stream.runCollect(steps), Function.identity);
});

// --- [DELIVERY]

const stopsRun = Result.match({ onFailure: Function.constTrue, onSuccess: (step: typeof Action.StepOutcome.Type) => step.proof === 'exit' || step.proof === 'skipped' || isUnanswered(step) });

const operateSource = Effect.fnUntraced(function* ({ target }: Run, operation: typeof InterfaceDescription.Operation.Type) {
    const linked = yield* target.source;
    const missing = operation._tag === 'pointer' ? Effect.succeedNone : AutomationToolsError.of({ _tag: 'Unsupported', capability: 'linkedSource' }, target.application.name);
    const route = yield* Option.match(linked, { onNone: () => missing, onSome: ({ operate }) => Effect.andThen(target.ensureAttached, Effect.asSome(operate(operation))) });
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
    const sourceOutcome = yield* AutomationError.toResult(Option.match(operation, { onNone: () => Effect.succeedNone, onSome: (value) => operateSource(run, value) }));
    const linkedOutcomes: (typeof Action.Outcome.Type)['outcomes'] = Result.match(sourceOutcome, { onFailure: (error) => [Result.fail(error)], onSuccess: (step) => Option.toArray(step).map(Result.succeed) });
    const linked = Array.isReadonlyArrayNonEmpty(linkedOutcomes);
    const source = run.record && !linked ? recordingSource(state, entries) : Option.none();
    const movie = Option.isSome(source) ? UndefinedOr.map(run.movie, (url) => ShownImages.movieUrl(url, index)) : undefined;
    const record = Option.map(source, (recorded) => ({ source: recorded, longestSide: Option.some(longestSide), keyFrameLimit: keyFrames, ...(movie !== undefined && { movie }) }));
    const uncertain = (cause: unknown) => AutomationError.of({ _tag: 'unansweredMayHaveRun' }, `step ${index}`, { cause });
    const requested = yield* Effect.transposeOption(Option.as(source, ShownImages.reserve));
    const request = AutomationClient.use((client) => client.act({ instance: target.watched.instance, steps: Array.map(entries, Struct.get('step')), ...Struct.pick(run, ['through', 'observe']), ...record.pipe(Option.bindTo('record'), Option.getOrUndefined) }));
    const attempted = Effect.matchCauseEffect(Effect.andThen(target.ensureAttached, request), {
        onSuccess: (reply) => Effect.succeed(Result.succeed(reply)),
        onFailure: (cause) => {
            const failure = Match.value(cause.reasons.length === 1 ? cause.reasons[0] : undefined).pipe(
                Match.when({ _tag: 'Fail' }, ({ error }) => (error._tag === 'RpcClientError' ? uncertain(error) : error)),
                Match.when({ _tag: 'Die', defect: Schema.isSchemaError }, ({ defect }) => uncertain(defect)),
                Match.orElse(Function.constUndefined),
            );
            return failure === undefined ? Effect.failCause(cause) : Effect.succeed(Result.fail(failure));
        },
    });
    const answer = yield* linked ? Effect.succeedNone : Effect.asSome(attempted);
    const reply = Option.flatMap(answer, Result.getSuccess);
    const recorded = Option.all({ source, requested, frames: Option.flatMapNullishOr(reply, Struct.get('frames')), after: Option.map(reply, Struct.get('state')) });
    const captured = Option.exists(recorded, ({ frames }) => Result.isSuccess(frames) && Array.isReadonlyArrayNonEmpty(frames.success));
    const unavailable = linked ? 'linkedSource' : 'noSource';
    const reason = Option.isSome(source) ? 'noFrames' : unavailable;
    const gap = run.record && !captured ? Option.some({ steps: Array.dedupe(entries.map(Struct.get('index'))), reason } as const) : Option.none();
    const outcomes = Option.match(answer, { onNone: () => linkedOutcomes, onSome: (native) => entries.map((entry, position) => Result.flatMap(native, ({ outcomes: rows }) => rows[position] ?? Result.fail(AutomationError.of({ _tag: 'invalidReply' }, `step ${entry.index}`)))) });
    const after = Option.match(reply, { onNone: () => state, onSome: Struct.get('state') });
    return { entries, reply, before: state, after, stopped: after._tag === 'exited' || outcomes.some(stopsRun) || !(yield* target.isAttached), outcomes, recorded: Option.map(recorded, Struct.assign({ movies: captured ? Array.fromNullishOr(movie) : [] })), gap };
});

const runBatch = Effect.fnUntraced(function* (run: Run, { state, index }: { readonly state: Instance['state']; readonly index: number }) {
    const [resolved, refusals] = yield* resolveBatch(run, state, index);
    const settled = Array.take(resolved, (refusals[0]?.from ?? run.steps.length) - index);
    const next = index + settled.length;
    const entries = Array.dedupeWith(settled.flat(), (each, other) => each.opener && other.opener && Equal.equals(each.step, other.step));
    const groups = Array.isReadonlyArrayNonEmpty(entries) ? Array.groupWith(entries, (left, right) => Option.isNone(left.operation) && Option.isNone(right.operation)) : [];
    const deliveries = yield* Stream.fromIterable(groups).pipe(
        Stream.mapAccumEffect(
            () => state,
            (before, group) => Effect.map(send(run, before, group), (delivery) => [delivery.after, [delivery]] as const),
        ),
        Stream.takeUntil(Struct.get('stopped')),
        Stream.runCollect,
    );
    const failedSteps = refusals.map(({ index: failed, failure }) => ({ index: failed, opener: false, outcome: Result.fail(failure) }));
    const last = deliveries.at(-1);
    const after = last?.after ?? state;
    const continues = refusals.length === 0 && next < run.steps.length && last?.stopped === false;
    const unreadable = yield* continues && next <= run.lastOutline && Target.isResponding(after) ? run.target.read().pipe(AutomationError.toResult, Effect.map(Result.getFailure)) : Effect.succeedNone;
    return [[{ deliveries, failedSteps, unreadable }], continues ? Option.some({ state: after, index: next }) : Option.none()] as const;
});

// --- [EXECUTION]

const isContainerChange = InstanceEvent.fields.change.isAnyOf(['opened', 'closed', 'prompting']);
const needsOutline = Match.typeTags<Pending>()({ hold: Function.constFalse, key: ({ at }) => isAddress(at), pointer: ({ pointer, path, in: container }) => !isReference(pointer) || container !== undefined || path?.some(isAddress) === true, press: ({ at }) => isAddress(at) });

const refresh = Effect.fnUntraced(function* (target: ApplicationInterface, state: Instance['state'], succeeded: readonly Step[], observed: readonly InstanceEvent[]) {
    const lifecycle = new Map(observed.flatMap(({ sequence, change }) => (isContainerChange(change) ? [[change.container, { sequence, change }] as const] : []))).values().toArray();
    const refreshes = yield* target.modify((current) => {
        const admitted = lifecycle.filter(({ sequence, change }) => !Option.exists(current, (outline) => Option.exists(HashMap.get(outline.containerReads, change.container), (row) => row.sequence > sequence)));
        const [closed, opened] = Array.partition(admitted, ({ sequence, change }) => (change._tag === 'closed' ? Result.succeed({ sequence, ref: change.container, facts: Array.fromNullishOr(change.front).map((front) => `front: ${front}`) }) : Result.fail({ sequence, ref: change.container })));
        const last = Option.map(current, (outline) => closed.reduce((next, each) => next.close(each), outline));
        const closedRefs = new Set(closed.map(Struct.get('ref')));
        const unread = opened.filter(({ sequence, ref }) => !Option.exists(last, (outline) => outline.hasRead(ref, sequence))).map(Struct.get('ref'));
        const touched = Option.all(
            succeeded.map((step) =>
                Option.gen(function* () {
                    const node = yield* (yield* last).get(yield* refOf(step));
                    const { kind, ref } = Array.lastNonEmpty(node.containers);
                    return yield* InterfaceOutline.Kinds.isTransient(kind) ? Option.none() : Option.some(ref);
                }),
            ),
        );
        const readWhole = Option.isNone(touched) && closedRefs.size + unread.length === 0;
        const containers = Array.dedupe([...unread, ...Option.getOrElse(touched, Array.empty<number>).filter((ref) => !closedRefs.has(ref))]);
        const scopes: readonly Parameters<ApplicationInterface['read']>[0][] = readWhole ? [undefined] : containers.map((ref) => ({ _tag: 'container', ref }));
        return [scopes, last];
    });
    const [, failures] = yield* Effect.partition(Target.isResponding(state) && Array.isReadonlyArrayNonEmpty(succeeded) ? Option.getOrElse(refreshes, () => []) : [], (scope) => Effect.mapError(target.read(scope), AutomationError.classify), { concurrency: 'unbounded' });
    return failures;
});

const act = Effect.fnUntraced(function* ({ steps, record = false, ...options }: ActParameters) {
    const { current, hostState } = yield* Target;
    const target = yield* current;
    const { watched } = target;
    const [{ awaitRunning, progress }, events, limits] = yield* Effect.all([ToolCall, Ref.make(Chunk.empty<InstanceEvent>()), AutomationTools.Limits]);
    const run: Run = { ...options, ...Struct.pick(limits, ['longestSide', 'keyFrames']), target, steps, lastOutline: steps.findLastIndex(needsOutline), record: record || options.movie !== undefined };
    yield* target.events.pipe(
        Stream.runForEach((event) => Ref.update(events, Chunk.append(event))),
        Effect.forkScoped({ startImmediately: true }),
    );
    const total = steps.length;
    const batches = yield* Stream.runCollect(Stream.paginate({ state: watched.state, index: 0 }, (batch) => Effect.andThen(progress({ progress: batch.index, total, message: `step ${batch.index + 1} of ${total}` }), runBatch(run, batch))));
    const deliveries = batches.flatMap(Struct.get('deliveries'));
    const toStepIndex = (entries: readonly Entry[], position: number) => entries[position]?.index ?? position;
    const results = deliveries.flatMap(({ entries, outcomes }) => Array.zipWith(entries, outcomes, (entry, outcome) => ({ ...entry, outcome: Result.map(outcome, (step) => (step.blockedBy === undefined ? step : { ...step, blockedBy: toStepIndex(entries, step.blockedBy) })) })));
    const replies = Array.getSomes(deliveries.map(Struct.get('reply')));
    const state = deliveries.at(-1)?.after ?? watched.state;
    const observed = Array.sortWith(Chunk.toReadonlyArray(yield* Ref.get(events)), Struct.get('sequence'), Order.Number);
    const refreshed = yield* AutomationError.toResult(refresh(target, state, results.filter(({ outcome }) => Result.isSuccess(outcome) && outcome.success.proof !== 'skipped').map(Struct.get('step')), observed));
    const proofs = results.flatMap(({ routeProof, operation, outcome }) => (Option.isSome(operation) || Result.isFailure(outcome) ? [] : Option.toArray(routeProof).map(({ build, address }) => ({ build, proof: { address, outcome } }))));
    const learned = yield* AutomationError.toResult(Array.isReadonlyArrayEmpty(proofs) ? Effect.void : target.learn((map) => proofs.reduce((next, { build, proof }) => (Equal.equals(build, map.build) ? next.recordRoute(proof) : next), map)));
    yield* awaitRunning;
    const recordings = deliveries.flatMap(({ entries, before, recorded }) => Option.toArray(recorded).map((recording) => ({ ...recording, entries, before })));
    const [readableRecordings, unreadableFrames] = Array.partition(recordings, ({ frames, entries, ...recording }) =>
        Result.map(frames, (listed) => ({ ...recording, frames: listed.map(({ markers = [], ...frame }) => ({ ...frame, markers: markers.map((marker) => (marker._tag === 'step' ? { ...marker, index: toStepIndex(entries, marker.index) } : marker)) })) })),
    );
    const images = yield* Effect.forEach(readableRecordings, ({ source, frames, requested, before, after }) => ShownImages.show(watched.instance, { source, frames: frames.map(Result.succeed), watch: Option.some(target.association), recorded: true, opening: target.opening, requested, before, after }));
    const [writtenFiles, unreadableFiles] = Array.partition(
        replies.flatMap((reply) => Array.fromNullishOr(reply.written)),
        Function.identity,
    );
    const frames = Array.getSuccesses(images.flat());
    const eventsShown = observed.map(Struct.get('change'));
    const refs = [...Array.getSuccesses(results.map(Struct.get('outcome'))).flatMap((step) => [step.resolved?.ref, step.evidence?.ref, step.openedContainer].flatMap(Array.fromNullishOr)), ...references.windows(state), ...frames.flatMap(references.image), ...eventsShown.flatMap(references.change)];
    yield* ApplicationInterface.issue(watched.instance, refs, { target });
    return {
        steps: [...results.map(Struct.pick(['index', 'opener', 'outcome'])), ...batches.flatMap(Struct.get('failedSteps'))],
        state,
        ...UndefinedOr.map(
            replies.findLast(({ diagnosis }) => diagnosis !== undefined),
            Struct.pick(['diagnosis']),
        ),
        ...UndefinedOr.map(
            replies.findLast(({ pasteboard, pasteboardChange }) => pasteboard !== undefined || pasteboardChange !== undefined),
            Struct.pick(['pasteboard', 'pasteboardChange']),
        ),
        ...(Array.isReadonlyArrayNonEmpty(writtenFiles) && { written: writtenFiles.flat() }),
        frames,
        unreadable: [...unreadableFiles, ...unreadableFrames, ...Array.getSomes(batches.map(Struct.get('unreadable'))), ...Result.getOrElse(refreshed, Array.of), ...Option.toArray(Result.getFailure(learned))],
        released: replies.flatMap(Struct.get('released')),
        movies: readableRecordings.flatMap(Struct.get('movies')),
        recordingGaps: Array.getSomes(deliveries.map(Struct.get('gap'))),
        events: eventsShown,
        ...(yield* hostState(
            [watched.instance],
            results.some(({ outcome }) => Result.match(outcome, { onFailure: Function.constTrue, onSuccess: isUnanswered })),
        )),
    } satisfies Tool.Success<(typeof AutomationTools)['tools']['act']>;
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { act };
