import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { Handle } from '@rasm/mcp/handle';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Chunk, Data, Effect, Equal, Function, HashMap, HashSet, Match, Option, Order, Predicate, Ref, Result, Schema, Stream, Struct, Tuple, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { ShownImages } from '#/shown-images';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Given = Tool.Parameters<(typeof AutomationTools)['tools']['act']>;
type Step = typeof Action.Step.Type;
type Node = ReturnType<InterfaceOutline['recall']>[number];
type Contact = Data.TaggedEnum<{ Key: Pick<typeof Action.Step.cases.key.Type, 'key' | 'text'>; Button: Required<Pick<typeof Action.Step.cases.pointer.Type, 'button'>>; Wheel: object }>;
interface Entry {
    readonly index: number;
    readonly opener: boolean;
    readonly step: Step;
    readonly proving: Option.Option<Omit<Parameters<InterfaceMap['prove']>[0], 'outcome'>>;
    readonly operation: Option.Option<typeof InterfaceDescription.Operation.Type>;
}
interface Pending {
    readonly index: number;
    readonly step: Given['steps'][number];
}
interface Run extends Pick<Given, 'through' | 'observe' | 'into'>, Required<Pick<Given, 'record'>>, Pick<(typeof AutomationTools.Limits)['Service'], 'longestSide' | 'keyFrames'> {
    readonly target: ApplicationInterface;
}

const Contact = Data.taggedEnum<Contact>();
const { source: Source } = Capture.fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDrawn = Schema.is(InterfaceDescription.Operation.cases.pointer);
const isReference = Schema.is(InterfaceQuery.ElementReference);
const isSample = Schema.is(Action.PointerInput.fields.pointer);
const mayHaveRun = AutomationError.hasReason('unansweredMayHaveRun');
const plain = (index: number, step: Step, known: Partial<Entry> = {}): Entry => ({ index, step, opener: false, proving: Option.none(), operation: Option.none(), ...known });
const refOf = Action.Step.match({ key: ({ at }) => Option.liftPredicate(at, Predicate.isNumber), pointer: ({ pointer }) => Option.liftPredicate(pointer, Predicate.isNumber), press: ({ at }) => Option.liftPredicate(at, Predicate.isNumber), hold: () => Option.none<number>() });
const isUnanswered = ({ proof, tried }: typeof Action.StepOutcome.Type) => proof === 'unanswered' || (proof === 'posted' && Option.exists(Array.last(tried), ({ failure }) => mayHaveRun(failure)));
const isEnding = ({ outcomes }: { readonly outcomes: (typeof Action.Outcome.Type)['outcomes'] }) => outcomes.some(Result.match({ onFailure: Function.constTrue, onSuccess: (step) => step.proof === 'exit' || step.proof === 'skipped' || isUnanswered(step) }));
const isResponding = Instance.State.matchOrElse({ running: ({ status }) => status._tag === 'responding' }, Function.constFalse);

// --- [BATCHES]

const Opening = { key: Schema.is(Shortcut.KeyName.pick(['return', 'enter', 'escape'])), modifier: Schema.is(Shortcut.Modifier.pick(['command', 'control'])), text: /[\n\r]/v };
const mayOpen = Action.Step.match({ hold: Function.constFalse, press: Function.constTrue, pointer: ({ button, by }) => button !== 'none' || by !== undefined, key: ({ key, text = '', modifiers }) => Opening.key(key) || Opening.text.test(text) || modifiers.some(Opening.modifier) });
const contactOf = Action.Step.matchOrElse({ key: ({ edge, ...pressed }) => ({ edge, contact: Contact.Key(Struct.pick(pressed, ['key', 'text'])) }), pointer: ({ edge, by, button = 'left' }) => ({ edge, contact: by === undefined ? Contact.Button({ button }) : Contact.Wheel() }) }, () => ({ edge: undefined }));

// --- [RESOLVING]

const proofAt = ({ element, containers }: Node) => (element._tag === 'control' ? Option.some({ container: Array.lastNonEmpty<{ readonly locator: string }>(containers).locator, control: element.locator }) : Option.none());
const resolveTarget = Effect.fnUntraced(function* (target: ApplicationInterface, index: number, at: number | string) {
    return yield* Result.match(yield* target.resolveOrRef(at), {
        onFailure: (ref) => Effect.succeed({ ref, node: Option.none<Node>(), opening: Array.empty<Entry>() }),
        onSuccess: Effect.fnUntraced(function* (node) {
            const openers = yield* Effect.fromResult((yield* target.outline()).openers(node));
            const [ref, ...refs] = yield* target.intern(Array.prepend(openers, node));
            const opening = Array.zipWith(openers, refs, (opener, from) => plain(index, { _tag: 'press', at: from }, { opener: true, proving: Option.map(proofAt(opener), (place) => ({ at: place, from: 'accessibility' as const })) }));
            return { ref, node: Option.some(node), opening };
        }),
    });
});

const resolvePointer = Effect.fnUntraced(function* ({ target, through }: Run, state: Instance['state'], index: number, { in: within, space, _tag, ...pointing }: Extract<Pending['step'], { readonly _tag: 'pointer' }>) {
    const toScreenPoint = yield* Effect.cached(target.screenPointOf({ state, within, space }));
    const resolvePosition = Match.type<typeof pointing.pointer>().pipe(
        Match.when(Predicate.or(Predicate.isNumber, Predicate.isString), (at) => Effect.map(resolveTarget(target, index, at), ({ ref, opening }) => ({ at: ref, windows: [], opening }))),
        Match.when(isReference, (at) => Effect.succeed({ at, windows: [], opening: [] })),
        Match.orElse((sample) =>
            toScreenPoint.pipe(
                Effect.flatMap((point) => Effect.fromResult(point(Tuple.pick(sample, [0, 1])))),
                Effect.map(({ at: [x, y], windows }) => ({ at: Tuple.evolve(sample, [Function.constant(x), Function.constant(y)]), windows, opening: [] })),
            ),
        ),
    );
    const positions = yield* Effect.forEach(Array.prepend(pointing.path ?? [], pointing.pointer), resolvePosition);
    const [first, ...rest] = positions;
    const opened = new Set(first.opening.map(({ step }) => refOf(step)).flatMap(Option.toArray));
    yield* rest.some(({ opening }) => opening.some(({ step }) => !Option.exists(refOf(step), (ref) => opened.has(ref)))) ? AutomationError.of({ _tag: 'notOpen' }, 'pointer path', { values: ['open the waypoint’s container before starting the gesture'] }) : Effect.void;
    const { at } = first;
    const path = rest.map(Struct.get('at'));
    const isDrawable = pointing.from === undefined && through === undefined && path.every(isSample);
    const isCanvas = !isReference(at) && (isDrawable || Predicate.isNumber(at)) && Option.isSome(yield* target.source);
    const canvas = isCanvas ? (yield* target.outline()).region(at, first.windows) : Option.none();
    const pointer = Predicate.isNumber(at) ? Option.match(canvas, { onNone: () => at, onSome: Struct.get('center') }) : at;
    const operation = Option.flatMap(isDrawable ? canvas : Option.none(), ({ locator }) => Option.liftPredicate({ _tag, locator, input: { ...pointing, pointer, path } }, isDrawn));
    const windows = Array.dedupe([...positions.flatMap(Struct.get('windows')), ...Option.toArray(canvas).flatMap(({ window }) => Array.fromNullishOr(window))]);
    return [...first.opening, plain(index, { _tag, ...pointing, pointer, path, ...(Array.isReadonlyArrayNonEmpty(windows) && { windows }) }, { operation })];
});
const resolvePress = Effect.fnUntraced(function* ({ target, through }: Run, index: number, { at, ...pressed }: Omit<Extract<Pending['step'], { readonly _tag: 'press' }>, 'at'> & { readonly at: number | string }) {
    const { ref, node, opening } = yield* resolveTarget(target, index, at);
    const { map, sourcePaths } = yield* target.outline();
    const isPlain = pressed.action === undefined && pressed.from === undefined && through === undefined;
    const learned = isPlain ? Option.flatMap(node, proofAt) : Option.none();
    const passed = Option.flatMap(learned, (place) => map.route(place));
    return [
        ...opening,
        plain(
            index,
            { ...pressed, at: ref, ...Option.match(passed, { onNone: () => ({}), onSome: (from) => ({ from }) }) },
            {
                proving: Option.map(learned, (place) => ({ at: place, from: Option.getOrElse(passed, () => 'accessibility' as const) })),
                operation:
                    isPlain && pressed.range === undefined
                        ? sourcePaths.pipe(
                              HashMap.get(ref),
                              Option.map((locator) => ({ locator, ...Struct.pick(pressed, ['_tag', 'to']) })),
                          )
                        : Option.none(),
            },
        ),
    ];
});
const resolveKey = Effect.fnUntraced(function* ({ target }: Run, index: number, { at, ...keyed }: Extract<Pending['step'], { readonly _tag: 'key' }>) {
    const isElement = Predicate.isNumber(at) || Predicate.isString(at);
    const { ref, opening } = yield* isElement ? resolveTarget(target, index, at) : Effect.succeed({ ref: at, opening: [] });
    return [...opening, plain(index, { ...keyed, ...(ref !== undefined && { at: ref }) })];
});
const resolveBatch = Effect.fnUntraced(function* (run: Run, state: Instance['state'], rest: readonly Pending[]) {
    const steps = yield* Stream.fromIterable(rest).pipe(
        Stream.mapAccumEffect(
            () => HashSet.empty<Contact>(),
            (pressed, { index, step }) =>
                Match.valueTags(step, {
                    hold: (holding) => Effect.succeed([plain(index, holding)]),
                    key: (keyed) => resolveKey(run, index, keyed),
                    pointer: (pointing) => resolvePointer(run, state, index, pointing),
                    press: ({ at, ...action }) => (isReference(at) ? Effect.succeed([plain(index, { ...action, at })]) : resolvePress(run, index, { ...action, at })),
                }).pipe(
                    Effect.mapError(AutomationError.classify),
                    Effect.result,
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

const draw = Effect.fnUntraced(function* ({ target }: Run, operation: typeof InterfaceDescription.Operation.Type) {
    const linked = yield* target.source;
    const missing = operation._tag === 'pointer' ? Effect.succeedNone : AutomationToolsError.of({ _tag: 'Unsupported', capability: 'linkedSource' }, target.application.name);
    const route = yield* Option.match(linked, { onNone: () => missing, onSome: ({ operate }) => Effect.asSome(operate(operation)) });
    return Option.map(route, (taken) => Action.StepOutcome.make({ proof: 'accepted', ...(Action.Route.guards.source(taken) && { route: taken }) }));
});
const send = Effect.fnUntraced(function* (run: Run, state: Instance['state'], entries: Array.NonEmptyReadonlyArray<Entry>, isRecorded: boolean) {
    const { target, into, longestSide, keyFrames } = run;
    const { index, operation, step } = Array.headNonEmpty(entries);
    const drawn = yield* Option.match(operation, { onNone: () => Effect.succeedNone, onSome: (drawing) => draw(run, drawing) }).pipe(
        Effect.mapError(AutomationError.classify),
        Effect.result,
        Effect.map(Result.match({ onFailure: (error): Option.Option<(typeof Action.Outcome.Type)['outcomes'][number]> => error.pipe(Result.fail, Option.some), onSuccess: Option.map(Result.succeed) })),
    );
    const pointed = step._tag === 'pointer' ? Option.filter(Option.fromUndefinedOr(step.windows), Array.isReadonlyArrayNonEmpty) : Option.none();
    const windows = Option.orElse(pointed, () => Option.map(Instance.frontWindow(state), ({ number }) => Array.of(number)));
    const source = Option.firstSomeOf([Option.map(windows, (numbers) => Source.cases.windows.make({ numbers })), Option.map(refOf(step), (ref) => Source.cases.element.make({ ref }))]);
    const movie = UndefinedOr.map(into, (url) => ShownImages.movie(url, index));
    const record = Option.map(isRecorded ? source : Option.none(), (recorded) => ({ source: recorded, longestSide: Option.some(longestSide), keyFrameLimit: keyFrames, ...(movie !== undefined && { movie }) }));
    const request = AutomationClient.use((client) => client.act({ instance: target.live.instance, steps: Array.map(entries, Struct.get('step')), ...Struct.pick(run, ['through', 'observe']), ...record.pipe(Option.bindTo('record'), Option.getOrUndefined) }));
    const acted = yield* Option.isNone(drawn) ? Effect.asSome(request) : Effect.succeedNone;
    const recorded = Option.all({ source, frames: Option.flatMapNullishOr(acted, Struct.get('frames')), after: Option.map(acted, Struct.get('state')) });
    return { entries, acted, before: state, outcomes: Option.match(acted, { onNone: () => Option.toArray(drawn), onSome: Struct.get('outcomes') }), recorded: Option.map(recorded, Struct.assign({ movies: Array.fromNullishOr(movie) })) };
});

const runBatch = Effect.fnUntraced(function* (run: Run, { state, rest }: { readonly state: Instance['state']; readonly rest: readonly Pending[] }) {
    const [resolved, refusals] = yield* resolveBatch(run, state, rest);
    const left = Array.drop(rest, resolved.length);
    const entries = Array.dedupeWith(resolved.flat(), (each, other) => each.opener && other.opener && Equal.equals(each.step, other.step));
    const isRecorded = run.record && entries.every(({ operation }) => Option.isNone(operation));
    const groups = Array.isReadonlyArrayNonEmpty(entries) ? Array.groupWith(entries, (each, next) => Option.isNone(each.operation) && Option.isNone(next.operation)) : [];
    const sent = yield* Stream.fromIterable(groups).pipe(
        Stream.mapEffect((group) => send(run, state, group, isRecorded)),
        Stream.takeUntil(isEnding),
        Stream.runCollect,
    );
    const refused = Array.isReadonlyArrayEmpty(entries) ? Array.zipWith(left, refusals, ({ index }, failure) => ({ index, opener: false, outcome: Result.fail(failure) })) : [];
    const after = Option.match(
        Array.findLast(sent, ({ acted }) => acted),
        { onNone: () => state, onSome: Struct.get('state') },
    );
    const continues = Array.isReadonlyArrayNonEmpty(left) && Array.isReadonlyArrayEmpty(refused) && !Option.exists(Array.last(sent), isEnding);
    const needsInterface = left.some(({ step }) => step._tag === 'pointer' || step._tag === 'press' || (step._tag === 'key' && step.at !== undefined));
    yield* continues && needsInterface && isResponding(after) ? Effect.ignore(run.target.read()) : Effect.void;
    return [[{ sent, refused }], continues ? Option.some({ state: after, rest: left }) : Option.none()] as const;
});

// --- [REFRESHING]

const refresh = Effect.fnUntraced(function* (target: ApplicationInterface, state: Instance['state'], succeeded: readonly Step[], observed: readonly InstanceEvent[]) {
    const lifecycle = new Map(observed.flatMap(({ sequence, change }) => (change._tag === 'opened' || change._tag === 'closed' || change._tag === 'prompting' ? [[change.container, { sequence, change }] as const] : []))).values().toArray();
    const closed = lifecycle.flatMap(({ sequence, change }) => (change._tag === 'closed' ? [{ sequence, ref: change.container, facts: Array.fromNullishOr(change.front).map((front) => `front: ${front}`) }] : []));
    const opened = lifecycle.flatMap(({ change }) => (change._tag === 'closed' ? [] : [change.container]));
    const gone = new Set(closed.map(Struct.get('ref')));
    yield* Array.isReadonlyArrayNonEmpty(closed)
        ? Handle.use((handle) =>
              handle.update(
                  ApplicationInterface.Current,
                  Option.map((outline) => (outline.instance === target.live.instance ? closed.reduce((next, each) => next.close(each), outline) : outline)),
              ),
          )
        : Effect.void;
    const last = yield* target.last();
    const containers = Option.all(
        succeeded.map((step) =>
            Option.gen(function* () {
                const node = yield* (yield* last).get(yield* refOf(step));
                const { kind, ref } = Array.lastNonEmpty(node.containers);
                return yield* InterfaceOutline.Kinds.transient(kind) ? Option.none() : Option.some(ref);
            }),
        ),
    );
    const touched = Option.map(containers, (refs) => refs.filter((ref) => !gone.has(ref)));
    const known = Array.isReadonlyArrayNonEmpty(lifecycle) ? Option.some(Array.empty<number>()) : Option.none();
    const refs = Option.map(Option.firstSomeOf([touched, known]), (within) => Array.dedupe([...opened, ...within]));
    yield* isResponding(state) && Array.isReadonlyArrayNonEmpty(succeeded) ? Option.match(refs, { onNone: () => Effect.ignore(target.read()), onSome: Effect.forEach((ref) => Effect.ignore(target.read({ _tag: 'container', ref })), { concurrency: 'unbounded', discard: true }) }) : Effect.void;
});

const act = Effect.fnUntraced(function* ({ steps, record = false, ...given }: Given) {
    const { current, condition } = yield* Target;
    const target = yield* current;
    const { live } = target;
    const [client, maps, { awaitRunning, progress }, seen, limits] = yield* Effect.all([AutomationClient, InterfaceMaps, ToolCall, Ref.make(Chunk.empty<InstanceEvent>()), AutomationTools.Limits]);
    const run: Run = { ...given, ...Struct.pick(limits, ['longestSide', 'keyFrames']), target, record: record || given.into !== undefined };
    yield* client.changes.pipe(
        Stream.filter(({ instance }) => instance === live.instance),
        Stream.runForEach((event) => Ref.update(seen, Chunk.append(event))),
        Effect.forkScoped({ startImmediately: true }),
    );
    const total = steps.length;
    const batches = yield* Stream.runCollect(
        Stream.paginate({ state: live.state, rest: steps.map((step, index): Pending => ({ index, step })) }, (batch) => {
            const done = total - batch.rest.length;
            return Effect.andThen(progress({ progress: done, total, message: `step ${done + 1} of ${total}` }), runBatch(run, batch));
        }),
    );
    const sent = batches.flatMap(Struct.get('sent'));
    const numbered = (entries: readonly Entry[]) => (at: number) => entries[at]?.index ?? at;
    const ran = sent.flatMap(({ entries, outcomes }) => Array.zipWith(entries, outcomes, (entry, outcome) => ({ ...entry, outcome: Result.map(outcome, (step) => (step.blockedBy === undefined ? step : { ...step, blockedBy: numbered(entries)(step.blockedBy) })) })));
    const replies = sent.flatMap(({ acted }) => Option.toArray(acted));
    const state = Option.match(Array.last(replies), { onNone: () => live.state, onSome: Struct.get('state') });
    const observed = Array.sortWith(Chunk.toReadonlyArray(yield* Ref.get(seen)), Struct.get('sequence'), Order.Number);
    yield* refresh(target, state, ran.filter(({ outcome }) => Result.isSuccess(outcome)).map(Struct.get('step')), observed);
    const proofs = ran.flatMap(({ proving, operation, outcome }) => (Option.isSome(operation) ? [] : Option.toArray(proving).map((proof) => ({ ...proof, outcome }))));
    yield* maps.use(live, ({ update }) => update((map) => proofs.reduce((proven, proof) => proven.prove(proof), map)));
    yield* awaitRunning;

    // --- [RESULTS]

    const recordings = sent.flatMap(({ entries, before, recorded }) => Option.toArray(recorded).map((recording) => ({ ...recording, entries, before })));
    const [taken, unseen] = Array.partition(recordings, ({ frames, entries, ...recording }) =>
        Result.map(frames, (listed) => ({ ...recording, frames: listed.map(({ markers = [], ...frame }) => ({ ...frame, markers: markers.map((marker) => (marker._tag === 'step' ? { ...marker, index: numbered(entries)(marker.index) } : marker)) })) })),
    );
    const shown = yield* Effect.forEach(taken, ({ source, frames, before, after }) => ShownImages.show(source, frames.map(Result.succeed), { instance: live.instance, state: after, before }));
    const [written, unwritten] = Array.partition(
        replies.flatMap((reply) => Array.fromNullishOr(reply.written)),
        Function.identity,
    );
    return {
        steps: [...ran.map(Struct.pick(['index', 'opener', 'outcome'])), ...batches.flatMap(Struct.get('refused'))],
        state,
        ...Option.match(
            Array.findLast(replies, ({ diagnosis }) => diagnosis !== undefined),
            { onNone: () => ({}), onSome: Struct.pick(['diagnosis']) },
        ),
        ...Option.match(
            Array.findLast(replies, ({ pasteboard, pasteboardChange }) => pasteboard !== undefined || pasteboardChange !== undefined),
            { onNone: () => ({}), onSome: Struct.pick(['pasteboard', 'pasteboardChange']) },
        ),
        ...(Array.isReadonlyArrayNonEmpty(written) && { written: written.flat() }),
        frames: Array.getSuccesses(shown.flat()),
        unread: [...unwritten, ...unseen],
        released: replies.flatMap(Struct.get('released')),
        movies: taken.flatMap(Struct.get('movies')),
        events: observed.map(Struct.get('change')),
        ...(yield* condition(
            [live.instance],
            ran.some(({ outcome }) => Result.match(outcome, { onFailure: Function.constTrue, onSuccess: isUnanswered })),
        )),
    } satisfies Tool.Success<(typeof AutomationTools)['tools']['act']>;
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { act };
