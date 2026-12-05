import { Report } from '@rasm/agent-report';
import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { ApplicationFailure } from '@rasm/macos-automation/failure';
import type { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, ByteSize, Cause, Duration, Effect, Equal, Formatter, Function, HashSet, Match, Number, Option, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import { InterfaceIndex } from '#/interface-index';
import { Outline } from '#/outline';
import { Target } from '#/target';
import { Tools } from '#/tools';
import { View } from '#/view';

// --- [TYPES] ---------------------------------------------------------------------------

type Current = Effect.Success<typeof Target.current>;
type Sample = (typeof Action.Input.Type)['pointer'];
type Delivered = (typeof Action.Outcome.Type)['outcomes'][number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROOFS = {
    accepted: 'accepted',
    change: 'changed',
    value: 'verified',
    scrollLimit: 'scroll limit',
    delivered: 'delivered',
    posted: 'posted',
    unanswered: 'unanswered, may have run',
    exit: 'exited',
    unchanged: 'unchanged',
} as const satisfies Record<Result.Result.Success<Delivered>['proof'], string>;

// --- [MODELS] --------------------------------------------------------------------------

const Step = Tools.act.parametersSchema.fields.steps.value;

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatJson = (value: Schema.Json): string =>
    Match.value(value).pipe(
        Match.when(Match.string, Report.quoted),
        Match.when(Match.number, (amount) => Report.format.count(amount)),
        Match.when(
            (held: Schema.Json): held is Schema.JsonArray => Array.isArray(held),
            (held) => held.map(formatJson).join(held.some((each) => Array.isArray(each)) ? ' ' : ','),
        ),
        Match.orElse(Formatter.format),
    );
const formatStep = (written: Record.ReadonlyRecord<string, Schema.Json>): readonly string[] =>
    Record.collect(written, (key, value) =>
        Match.value({ key, value }).pipe(
            Match.when({ value: (held: Schema.Json) => Array.isArray(held) && Array.isReadonlyArrayEmpty(held) }, Array.empty<string>),
            Match.when({ key: Match.is('to', 'range'), value: Match.string }, ({ value: text }) => [key, `text of ${Report.format.count(text.length, Outline.noun('character'))}`]),
            Match.when({ key: 'text', value: (held: Schema.Json): held is string => Predicate.isString(held) && held.length > 40 }, ({ value: text }) => [key, `text of ${Report.format.count(text.length, Outline.noun('character'))}`]),
            Match.orElse(() => [key, formatJson(value)]),
        ),
    ).flat();
const targetRef = Action.Step.match({
    key: ({ at }) => Option.fromUndefinedOr(at),
    pointer: ({ pointer }) => Option.liftPredicate(pointer, Predicate.isNumber),
    press: ({ at }) => Option.some(at),
    hold: () => Option.none<number>(),
});
const edgeContact = Action.Step.matchOrElse(
    {
        key: ({ edge, key, text }) => Option.map(Option.fromUndefinedOr(edge), (side) => [side, `key:${key ?? text ?? ''}`] as const),
        pointer: ({ edge, by, button }) => Option.map(Option.fromUndefinedOr(edge), (side) => [side, by === undefined ? `button:${button ?? 'left'}` : 'wheel'] as const),
    },
    Option.none,
);
const applyEdges = (held: HashSet.HashSet<string>, entries: readonly { readonly step: typeof Action.Step.Type }[]) =>
    Array.reduce(entries, held, (current, { step }) =>
        Option.match(edgeContact(step), {
            onNone: () => current,
            onSome: ([edge, key]) => (edge === 'down' ? HashSet.add(current, key) : HashSet.remove(current, key)),
        }),
    );
const isBatchable = Action.Step.match({
    hold: Function.constTrue,
    press: Function.constFalse,
    pointer: ({ button, by }) => button === 'none' && by === undefined,
    key: ({ key, text, modifiers }) => key !== 'return' && key !== 'enter' && key !== 'escape' && (text === undefined || !/[\r\n]/u.test(text)) && !modifiers.some((modifier) => modifier === 'command' || modifier === 'control'),
});
const locate = ({ element, containers }: Parameters<typeof InterfaceIndex.open>[1]) => (element._tag === 'control' ? Option.some({ container: Array.lastNonEmpty<{ readonly locator: string }>(containers).locator, control: element.locator }) : Option.none());
const place = (at: number | Sample, windows: readonly number[]) => ({ at, windows });
const ends = (outcome: Delivered) => Result.isFailure(outcome) || outcome.success.proof === 'exit';
const remedies = (application: string): Partial<Record.ReadonlyRecord<typeof ApplicationFailure.Reason.Type, NonNullable<Report['next']>>> => ({
    ...Struct.Record(['notOpen', 'absent', 'undelivered'], Report.toolCall(Tools.inspect, {})),
    ...Struct.Record(['noChangeSeen', 'unansweredMayHaveRun'], Report.toolCall(Tools.view, { of: 'front' })),
    ...Struct.Record(['noBackingStore', 'frontElsewhere'], Target.open(application, { activate: true })),
    alreadyRunning: Target.open(application, { new: true }),
});
const unread =
    (subject: string) =>
    ({ message }: Error): Report['rows'][number] => ({ head: [subject], value: 'unread', facts: [message] });
const read = Effect.fnUntraced(function* (target: Current) {
    const held = yield* InterfaceIndex.lastOf(target.live.instance);
    return yield* Option.match(held, { onNone: () => InterfaceIndex.read(target), onSome: (last) => Effect.succeed(last) });
});
const resolve = (target: Current, state: Instance['state'], { number, step, label }: { readonly number: number; readonly step: typeof Step.Type; readonly label: readonly string[] }) => {
    const { instance } = target.live;
    const plain = { number, label, opener: false, proving: Option.none<Omit<Parameters<InterfaceMap['prove']>[0], 'outcome'>>(), operation: Option.none<Parameters<Parameters<typeof InterfaceDescription.serve>[0]['operate']>[0]>() };
    const entry = (sent: typeof Action.Step.Type, stated: Partial<typeof plain> = {}) => ({ ...plain, ...stated, step: sent });
    const prepareTarget = Effect.fnUntraced(function* (at: string) {
        const node = yield* InterfaceIndex.reach(target, at);
        const held = yield* read(target);
        const openers = yield* Effect.fromResult(InterfaceIndex.open(held, node));
        const [ref, ...refs] = yield* Effect.forEach(Array.prepend(openers, node), (each) => InterfaceIndex.intern(instance, each), { concurrency: 'unbounded' });
        const opening = Array.zipWith(openers, refs, (opener, from) =>
            entry(Action.Step.cases.press.make({ at: from }), { opener: true, label: ['at', ...Option.toArray(Option.firstSomeOf([opener.token, opener.path])), 'to reach', at], proving: Option.map(locate(opener), (found) => ({ at: found, from: 'accessibility' as const })) }),
        );
        return { node, held, ref, opening };
    });
    return Match.value(step).pipe(
        Match.tagsExhaustive({
            hold: (held) => Effect.succeed([entry(held)]),
            key: ({ at, ...keyed }) =>
                Effect.map(Effect.transposeOption(Option.map(Option.fromUndefinedOr(at), prepareTarget)), (aimed) => [
                    ...Option.match(aimed, { onNone: Array.empty<ReturnType<typeof entry>>, onSome: ({ opening }) => opening }),
                    entry({ ...keyed, ...Option.getOrUndefined(Option.map(aimed, ({ ref }) => ({ at: ref }))) }),
                ]),
            pointer: Effect.fnUntraced(function* ({ in: within, _tag, ...pointing }: Extract<typeof Step.Type, { readonly _tag: 'pointer' }>) {
                const [viewed, found] = yield* Effect.all([Server.Handle.use((handle) => handle.get(View.FrameStore)), Effect.transposeOption(Option.map(Option.fromUndefinedOr(within), (at) => InterfaceIndex.reach(target, at)))]);
                const point = View.point(viewed, { instance, state, window: found });
                const sample = ([x, y, ...pen]: Sample) => Result.map(point([x, y]), (pixel) => place([...pixel.at, ...pen], pixel.windows));
                const [first, ...rest] = yield* Effect.forEach(
                    Array.prepend(pointing.path ?? [], pointing.pointer),
                    (at) => (Predicate.isString(at) ? Effect.map(prepareTarget(at), ({ ref, opening }) => ({ ...place(ref, []), opening })) : Effect.map(Effect.fromResult(sample(at)), (placed) => ({ ...placed, opening: Array.empty<ReturnType<typeof entry>>() }))),
                    { concurrency: 'unbounded' },
                );
                const held = yield* read(target);
                const regions = InterfaceIndex.list(held).flatMap(({ element }) => Option.toArray(Option.all({ ref: Option.some(element.ref), locator: InterfaceIndex.route(held, element.ref), frame: Option.fromUndefinedOr(element._tag === 'control' && element.kind === 'region' ? element.frame : undefined) })));
                const canvas = Array.findFirst(regions, ({ ref, frame: [[left, top], [width, height]] }) => (Predicate.isNumber(first.at) ? ref === first.at : first.at[0] >= left && first.at[0] < left + width && first.at[1] >= top && first.at[1] < top + height));
                const pointer = Option.match(canvas, { onNone: () => first.at, onSome: ({ frame: [[left, top], [width, height]] }): number | Sample => (Predicate.isNumber(first.at) ? [left + width / 2, top + height / 2] : first.at) });
                const path = rest.map((each) => each.at);
                const [refs, samples] = Array.partition(path, (each) => (Predicate.isNumber(each) ? Result.succeed(each) : Result.fail(each)));
                const windows = Array.dedupe([first, ...rest].flatMap((each) => each.windows));
                const canvasOperation = (pointing.button ?? 'left') === 'left' && pointing.by === undefined && pointing.edge === undefined && (pointing.count ?? 1) === 1;
                const operation = !canvasOperation || Predicate.isNumber(pointer) || Array.isReadonlyArrayNonEmpty(refs) ? Option.none() : Option.map(canvas, ({ locator }) => ({ _tag, locator, input: { ...pointing, pointer, path: samples } }));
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
                        { ...pressed, at: ref, ...Option.getOrUndefined(Option.map(passed, (from) => ({ from }))) },
                        {
                            proving: Option.map(learned, (found) => ({ at: found, from: Option.getOrElse(passed, () => 'accessibility' as const) })),
                            operation: Option.map(
                                Option.filter(InterfaceIndex.route(held, ref), () => implicit),
                                (locator) => ({ _tag: pressed._tag, locator, ...Option.getOrUndefined(to) }),
                            ),
                        },
                    ),
                ];
            }),
        }),
    );
};
const send = Effect.fnUntraced(function* (target: Current, state: Instance['state'], entries: Array.NonEmptyReadonlyArray<Effect.Success<ReturnType<typeof resolve>>[number]>, record: boolean) {
    const [server, side, linked] = yield* Effect.all([AutomationClient, View.Side, InterfaceIndex.Source]);
    const { operation, step } = Array.headNonEmpty(entries);
    const drawn = yield* Effect.transposeOption(Option.map(operation, (payload) => Effect.result(Effect.flatMap(linked(target.row), Option.match({ onNone: () => new Cause.NoSuchElementError(`linked source of ${target.row.name}`), onSome: (from) => from.operate(payload) })))));
    const source = Option.filter(Option.firstSomeOf([Option.map(View.front(state), (number): Capture['source'] => ({ _tag: 'windows', numbers: [number] })), Option.map(targetRef(step), (ref): Capture['source'] => ({ _tag: 'element', ref }))]), () => record);
    const acted = yield* Effect.when(
        server.act({ instance: target.live.instance, steps: Array.map(entries, (each) => each.step), ...Option.getOrUndefined(Option.map(source, (from) => ({ record: { source: from, longestSide: Option.some(side), keyFrameLimit: Tools.frames } }))) }),
        Effect.succeed(Option.match(drawn, { onNone: Function.constTrue, onSome: (answer) => Result.isFailure(answer) && step._tag === 'pointer' })),
    );
    const outcomes: readonly Delivered[] = Option.match(acted, {
        onNone: () => Option.toArray(drawn).map(Result.map((route) => ({ proof: 'accepted' as const, ...(Action.Route.guards.source(route) ? { route } : {}), tried: [], popUps: [] }))),
        onSome: (held) => held.outcomes,
    });
    const frames = Option.map(
        Option.flatMap(acted, (held) => Option.fromUndefinedOr(held.frames)),
        Result.map(Array.map(({ markers = [], ...frame }) => ({ ...frame, markers: markers.map((marker) => (marker._tag === 'step' ? { ...marker, index: (entries[marker.index]?.number ?? marker.index + 1) - 1 } : marker)) }))),
    );
    return { entries, outcomes, acted, recording: Option.all({ source, frames, before: Option.some(state) }) };
});
const executeBatch = (target: Current, record: boolean) =>
    Effect.fnUntraced(function* ({ state, rest }: { readonly state: Instance['state']; readonly rest: readonly Parameters<typeof resolve>[2][] }) {
        const resolved = yield* Stream.fromIterable(rest).pipe(
            Stream.mapAccumEffect(
                () => HashSet.empty<string>(),
                (held, each) =>
                    Effect.map(Effect.result(resolve(target, state, each)), (outcome) => {
                        const nextHeld = Result.isFailure(outcome) ? HashSet.empty<string>() : applyEdges(held, outcome.success);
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
        const ran = yield* Stream.fromIterable(groups).pipe(
            Stream.mapEffect((group) => send(target, state, group, recording)),
            Stream.takeUntil(({ outcomes }) => outcomes.some(ends)),
            Stream.runCollect,
        );
        const refused = Array.zipWith(left, Array.isReadonlyArrayEmpty(entries) ? refusals : [], (each, failure) => Result.fail({ ...each, failure }));
        const acted = Array.last(Array.getSomes(ran.map((each) => each.acted)));
        const next = { state: Option.match(acted, { onNone: () => state, onSome: (held) => held.state }), rest: left };
        const more = Option.liftPredicate(next, () => Array.isReadonlyArrayNonEmpty(left) && Array.isReadonlyArrayEmpty(refused) && !ran.some(({ outcomes }) => outcomes.some(ends)));
        const responding = Instance.State.matchOrElse(next.state, { running: ({ status }) => status._tag === 'responding' }, Function.constFalse);
        if (Option.isSome(more) && responding) {
            yield* Effect.ignore(InterfaceIndex.read(target));
        }
        return [[...ran.map((each) => Result.succeed(each)), ...refused], more] as const;
    });
const reportUsage = ({ usage, powerAssertions, load }: NonNullable<(typeof Action.Outcome.Type)['diagnosis']>) => [
    Result.match(usage, {
        onFailure: unread('usage'),
        onSuccess: ({ cause, duration, end, cpuByQoS, instructions, cycles, performanceInstructions, performanceCycles, energy, performanceEnergy, billedEnergy, servicedEnergy, ...spent }) => {
            const counted = {
                ...Struct.omit(spent, ['machSystemCalls', 'unixSystemCalls', 'messagesSent', 'messagesReceived', 'copyOnWriteFaults', 'childPageins', 'childIdleWakeups', 'childInterruptWakeups']),
                ...Record.mapKeys(cpuByQoS, (qos) => `${qos}Cpu`),
                ...Struct.pick(end, ['footprint', 'peakFootprint', 'neuralFootprint', 'threads', 'runningThreads', 'descriptors']),
            };
            const shown = Record.getSomes(
                Record.map(counted, (held) =>
                    Match.value(held).pipe(
                        Match.when(Duration.isDuration, (time) => Option.map(Option.liftPredicate(time, Predicate.not(Duration.isZero)), Report.format.duration)),
                        Match.when(ByteSize.isByteSize, (size) => Option.map(Option.liftPredicate(size, Predicate.not(ByteSize.isZero)), Report.format.bytes)),
                        Match.orElse((amount) => Option.map(Option.liftPredicate(amount, Number.isGreaterThan(0)), (each) => Report.format.count(each))),
                    ),
                ),
            );
            const asserted = Array.flatMap(Array.getSuccesses([powerAssertions]), (held) => Record.collect(held, (type, names) => `${type} (${Report.format.list(names)})`));
            return {
                head: ['usage'],
                value: cause,
                facts: [
                    Report.format.duration(duration),
                    ...Record.collect(shown, (key, text) => `${String.noCase()(key)}: ${text}`),
                    ...(cycles > 0 && instructions > 0 ? [`instructions per cycle: ${Report.format.count(instructions / cycles)}`, `performance core instructions: ${Report.format.percent(performanceInstructions / instructions)}`, `performance core cycles: ${Report.format.percent(performanceCycles / cycles)}`] : []),
                    ...(energy > 0 ? [`energy: ${Report.format.count(energy / 1e9)} J`, `performance core energy: ${Report.format.percent(performanceEnergy / energy)}`] : []),
                    ...Record.collect(Record.filter({ billedEnergy, servicedEnergy }, Number.isGreaterThan(0)), (key, nanojoules) => `${String.noCase()(key)}: ${Report.format.count(nanojoules / 1e9)} J`),
                    ...(Array.isReadonlyArrayEmpty(asserted) ? [] : [`power assertions: ${Report.format.list(asserted)}`]),
                ],
            };
        },
    }),
    Result.match(load, {
        onFailure: unread('load'),
        onSuccess: ({ processorIdle, vmStatistics: { swapins = 0, swapouts = 0 } }) => ({
            head: ['load'],
            facts: [...Array.fromNullishOr(processorIdle).map((idle) => `processor idle: ${Report.format.percent(idle)}`), ...Record.collect(Record.filter({ swapins, swapouts }, Number.isGreaterThan(0)), (key, pages) => `${key}: ${Report.format.count(pages)}`)],
        }),
    }),
];
const line = ({ shown, numbered, remedies: offered }: { readonly shown: InterfaceIndex; readonly numbered: boolean; readonly remedies: ReturnType<typeof remedies> }, { number, label }: { readonly number: number; readonly label: readonly string[] }, outcome: Delivered, sent: Option.Option<typeof Action.Step.Type>) => {
    const head = numbered ? [`${number}.`, ...label] : label;
    const name = (ref: number) => Option.match(InterfaceIndex.get(shown, ref), { onNone: Array.empty<string>, onSome: (node) => [...Option.toArray(node.token), ...Option.toArray(Option.map(node.name, Report.quoted))] });
    return Result.match(outcome, {
        onFailure: (failure) => {
            const known = Option.liftPredicate(failure, Schema.is(ApplicationFailure));
            const call = Option.flatMap(known, ({ reason }) => Option.fromUndefinedOr(offered[reason]));
            return { head, value: Option.isSome(sent) ? 'failed' : 'not run', facts: [failure.message], ...Option.getOrUndefined(Option.map(call, (held) => ({ call: held }))) };
        },
        onSuccess: ({ proof, evidence, resolved, openedContainer, route, activation, popUps, scrolled, restored }) => {
            const pointing = Option.filter(sent, Action.Step.isAnyOf(['pointer']));
            const wheel = Option.exists(pointing, ({ by }) => by !== undefined);
            const aimed = Option.flatMap(sent, targetRef);
            const proved = Array.fromNullishOr(evidence?.ref).filter((ref) => !Option.contains(aimed, ref));
            const status = Match.value({ resolved, proof, hover: !wheel && Option.exists(pointing, ({ button }) => button === 'none') }).pipe(
                Match.when({ resolved: Match.defined }, ({ resolved: found }) => [found.effect, ...name(found.ref)]),
                Match.when({ proof: Match.is('delivered', 'posted'), hover: true }, Array.empty<string>),
                Match.orElse(() => [PROOFS[proof], ...[...Array.fromNullishOr(openedContainer), ...proved].flatMap(name)]),
            );
            const routeFact = Action.Route.match({
                source: ({ member, approximated }) => [`drawn by ${member}`, ...(Array.isReadonlyArrayEmpty(approximated) ? [] : [`without ${Report.format.list(approximated)}`])],
                process: () => ['to process'],
                window: () => ['to window'],
                focused: () => ['to focused window'],
                system: () => ['via system'],
            });
            const accessible = (proof === 'accepted' || proof === 'change') && (resolved !== undefined || Option.exists(Option.filter(sent, Action.Step.isAnyOf(['press'])), ({ to, range }) => to === undefined && range === undefined));
            const closed = Record.filter({ closed: Array.countBy(popUps, (each) => each.closed), 'left open': Array.countBy(popUps, (each) => !each.closed) }, Number.isGreaterThan(0));
            return {
                head,
                ...Array.match(status, { onEmpty: () => ({}), onNonEmpty: (words) => ({ value: words.join(' ') }) }),
                facts: [
                    ...Array.fromNullishOr(evidence).map(({ change }) => `evidence: ${change}`),
                    ...Array.fromNullishOr(scrolled).flatMap((held) => Outline.scroll(held, wheel)),
                    ...Option.match(Option.fromUndefinedOr(route), { onNone: () => (accessible ? ['via Accessibility'] : []), onSome: routeFact }),
                    ...Array.fromNullishOr(activation).flatMap(
                        Instance.ActivationState.match({
                            background: () => ['opened behind'],
                            foreground: () => ['application in front'],
                            restored: ({ back }) => ['brought forward', back ? 'focus restored' : 'focus restoration refused'],
                        }),
                    ),
                    ...Record.collect(closed, (left, amount) => `${Report.format.count(amount, Outline.noun('popUp'))} ${left}`),
                    ...Array.fromNullishOr(restored).map(({ message }) => message),
                ],
            };
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Act = {
    remedies,
    run: Effect.fnUntraced(function* ({ steps, record = false }: Tool.Parameters<typeof Tools.act>) {
        const target = yield* Target.current;
        const { row, live } = target;
        const [maps, { awaitRunning }] = yield* Effect.all([InterfaceMap.Store, ToolCall]);
        const before = yield* read(target);
        const numbered = yield* Effect.forEach(steps, (step, at) => Effect.map(Effect.orDie(Schema.encodeEffect(Step)(step)), (written) => ({ number: at + 1, step, label: formatStep(written) })));
        const rounds = yield* Stream.runCollect(Stream.paginate({ state: live.state, rest: Array.fromIterable(numbered) }, executeBatch(target, record)));
        const [runs, refused] = Array.partition(rounds, Function.identity);
        const ran = runs.flatMap(({ entries, outcomes }) => Array.zipWith(entries, outcomes, (entry, outcome) => ({ ...entry, outcome })));
        const acted = Array.getSomes(runs.map((each) => each.acted));
        const recordings = Array.getSomes(runs.map((each) => each.recording));
        const state = Option.match(Array.last(acted), { onNone: () => live.state, onSome: (held) => held.state });
        const delivered = Array.getSuccesses(ran.map((each) => each.outcome));
        const answering = Instance.State.matchOrElse(state, { running: ({ status }) => status._tag === 'responding' }, Function.constFalse);
        const unanswered = delivered.some(({ proof }) => proof === 'unanswered');
        const touched = new Set([...ran.flatMap(({ step }) => Option.toArray(targetRef(step))), ...delivered.flatMap(({ resolved, evidence }) => [...Array.fromNullishOr(resolved?.ref), ...Array.fromNullishOr(evidence?.ref)])]);
        const after = yield* Effect.result(Effect.when(InterfaceIndex.read(target), Effect.succeed(Array.isReadonlyArrayNonEmpty(delivered) && answering)));
        const now = Result.getSuccess(after).pipe(
            Option.flatten,
            Option.getOrElse(() => before),
        );
        const changes = after.pipe(Result.map(Option.map((held) => Outline.changes(before, held, touched))));
        const proofs = ran.flatMap(({ proving, operation, outcome }) => (Option.isSome(operation) ? [] : Option.toArray(proving).map((held) => ({ ...held, outcome }))));
        yield* maps.use(live, ({ prove }) => prove(proofs));
        yield* awaitRunning;
        const subject = yield* Outline.subject(row.name, { instance: live.instance, state }, { troubled: unanswered || ran.some(({ outcome }) => Result.isFailure(outcome)), keyed: ran.some(({ step }) => step._tag === 'key' || (step._tag === 'press' && Predicate.isString(step.to))) });
        const clipboard = yield* Effect.transposeOption(
            Option.map(
                Array.findLast(acted, ({ pasteboard }) => Option.fromUndefinedOr(pasteboard)),
                (taken) =>
                    Effect.match(
                        Effect.flatMap(Effect.fromResult(taken), (pasteboard) => Outline.clipboard(live.instance, pasteboard, false)),
                        { onFailure: (failure) => [unread('clipboard')(failure)], onSuccess: Function.identity },
                    ),
            ),
        );
        const viewed = yield* Server.Handle.use((handle) => handle.get(View.FrameStore));
        const frames = yield* View.emitFrames(recordings.flatMap(({ source, before: started, frames: taken }) => Result.match(taken, { onFailure: Array.empty, onSuccess: (held) => View.formatFrames({ instance: live.instance, state, before: started, viewed }, source, held) })));
        const written = acted.flatMap((held) => Array.fromNullishOr(held.written));
        const seen = { shown: now, numbered: steps.length > 1, remedies: remedies(row.name) };
        const diagnosed = acted.flatMap(({ diagnosis }) => Array.fromNullishOr(diagnosis).map(Struct.get('faults')));
        const faults = Array.dedupe(Array.getSuccesses(diagnosed).flat());
        const reached = Array.last([...ran.flatMap(({ opener, number }) => (opener ? [] : [number])), ...refused.map(({ number }) => number)]);
        const unrun = Array.drop(numbered, Option.getOrUndefined(reached) ?? 0);
        return new Report({
            rows: [
                ...subject,
                ...ran.map((each) => line(seen, each, each.outcome, Option.some(each.step))),
                ...refused.map((each) => line(seen, each, Result.fail(each.failure), Option.none())),
                ...Array.match(unrun, { onEmpty: Array.empty, onNonEmpty: (rest) => [{ head: ['not run'], value: Report.format.list(rest.map(({ number, label }) => ['step', `${number}`, ...label].join(' '))) }] }),
                ...Result.match(changes, {
                    onFailure: (failure) => [unread('changes')(failure)],
                    onSuccess: Option.match({ onNone: Array.empty<Report['rows'][number]>, onSome: (lines) => (Array.isReadonlyArrayEmpty(lines) ? [{ head: ['outline unchanged'] }] : lines) }),
                }),
                ...(answering && !unanswered ? [] : Option.toArray(Option.flatMapNullishOr(Array.last(acted), (held) => held.diagnosis)).flatMap(reportUsage)),
                ...Array.match(faults, {
                    onEmpty: Array.empty,
                    onNonEmpty: (held) => [{ head: ['faults'], rows: held.map(({ level, subsystem, category, composedMessage }) => ({ head: [level, subsystem, category].filter(Predicate.isNotUndefined).filter(String.isNonEmpty), value: Report.quoted(composedMessage) })) }],
                }),
                ...Array.getFailures(diagnosed).map(unread('faults')),
                ...acted.flatMap(({ released }) => released).map(({ message }) => ({ head: ['cleanup'], value: 'failed', facts: [message] })),
                ...Array.dedupe(Array.getFailures(written).map(unread('written'))),
                ...Array.match(Array.getSuccesses(written).flat(), { onEmpty: Array.empty, onNonEmpty: (urls) => [{ head: ['written'], value: Report.format.list(urls.map((url) => Report.quoted(Target.path(url)))) }] }),
                ...Option.getOrElse(clipboard, Array.empty),
                ...Array.getFailures(recordings.map((each) => each.frames)).map(unread('recording')),
                ...frames,
                ...(record && Array.isReadonlyArrayNonEmpty(runs) && Array.isReadonlyArrayEmpty(recordings) ? [{ head: ['not recorded'], value: ran.some(({ operation }) => Option.isSome(operation)) ? 'linked source ran step' : 'no window shown, no element aimed at' }] : []),
            ],
        });
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Act };
