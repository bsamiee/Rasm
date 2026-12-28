import { assert, it } from '@effect/vitest';
import { assertUndefined } from '@effect/vitest/utils';
import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { Array, DateTime, Effect, Number, Option, Queue, Ref, Result, Schema, Struct } from 'effect';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFrames = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ markers: Schema.Array(Schema.Json) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, entry, frame, instance, open, storedControl, window } = FakeApplication;
const canvasRefusal = AutomationError.of({ _tag: 'notOpen' }, 'canvas');
const partialDelivery = { inputDelivery: { posted: 4, processReceipt: false, receivedEvent: 2, uncertain: true }, observationFailure: AutomationError.of({ _tag: 'unansweredMayHaveRun' }, 'event receipt') };
const opening = { action: 'open', application: instance.instance } as const;
const bound = { session: '550e8400-e29b-41d4-a716-446655440000', slot: 1 } as const;
const refusalOf = ({ reason, message }: AutomationError) => ({ $error: { _tag: 'AutomationError', reason: reason._tag, values: [], message } });
const proved = (steps: readonly unknown[], outcome: Parameters<typeof Action.StepOutcome.make>[0]) => ({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make(outcome))), state: instance.state, released: [] });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { last: Action.StepOutcome.make({ proof: 'change', evidence: { change: 'focused' }, ...partialDelivery }), continues: true },
    {
        last: Action.StepOutcome.make({
            proof: 'posted',
            ...partialDelivery,
            tried: [
                { route: 'window', failure: AutomationError.of({ _tag: 'unansweredMayHaveRun' }, 'return') },
                { route: 'window', failure: canvasRefusal },
            ],
        }),
        continues: false,
    },
])('keeps a key held within a batch, and sends the next batch only where the last reply permits it ($last.proof)', ({ last, continues }) =>
    Effect.gen(function* () {
        const batches = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const { call } = yield* open({
            client: {
                act: ({ steps, record }) =>
                    Ref.update(batches, Array.append(steps)).pipe(
                        Effect.as({
                            outcomes: steps.map((_, index) => Result.succeed(index === 3 ? last : Action.StepOutcome.make({ proof: (['delivered', 'posted', 'unchanged'] as const)[index] ?? 'unanswered' }))),
                            state: instance.state,
                            released: [],
                            ...(record !== undefined && { frames: Result.succeed([Struct.assign(frame, { markers: [{ _tag: 'step' as const, index: 0, at: DateTime.makeUnsafe(1234) }] })]) }),
                        }),
                    ),
            },
        });
        yield* call('applications', opening);
        const { value } = yield* call('act', { steps: [{ key: 'a', edge: 'down' }, { key: 'escape' }, { key: 'a', edge: 'up' }, { key: 'return' }, { key: 'b' }], record: true });
        assert.deepStrictEqual(
            (yield* Ref.get(batches)).map((steps) => steps.map((step) => (step._tag === 'key' ? [step.key, step.edge] : step._tag))),
            [
                [
                    ['a', 'down'],
                    ['escape', undefined],
                    ['a', 'up'],
                    ['return', undefined],
                ],
                ...(continues ? [[['b', undefined]]] : []),
            ],
        );
        const steps = yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ index: Schema.Int, outcome: Schema.Struct({ proof: Schema.String, inputDelivery: Schema.optionalKey(Schema.JsonObject), observationFailure: Schema.optionalKey(Schema.JsonObject) }) })))(value['steps']);
        assert.deepStrictEqual(steps[3]?.outcome.inputDelivery, { posted: 4, processReceipt: false, receivedEvent: 2, uncertain: true });
        assert.deepStrictEqual(steps[3]?.outcome.observationFailure, { _tag: 'AutomationError', reason: 'unansweredMayHaveRun', values: [], message: 'event receipt unanswered may have run' });
        assert.deepStrictEqual(
            steps.map(({ index, outcome }) => [index, outcome.proof]),
            [[0, 'delivered'], [1, 'posted'], [2, 'unchanged'], [3, last.proof], ...(continues ? [[4, 'delivered']] : [])],
        );
        const marker = (index: number) => ({ _tag: 'step', index, at: '1970-01-01T00:00:01.234Z' });
        assert.deepStrictEqual(
            (yield* decodeFrames(value['frames'])).flatMap(({ markers }) => markers),
            [marker(0), ...(continues ? [marker(4)] : [])],
        );
    }),
);

it.effect('keeps the files and frames of the batches that could be read beside the failure of the one that could not', () =>
    Effect.gen(function* () {
        const unreadable = AutomationError.of({ _tag: 'absent' }, 'saved file');
        const saved = new URL('file:///synthetic/saved.sketch');
        const replies = yield* Ref.make([
            { written: Result.fail(unreadable), frames: Result.succeed([frame]) },
            { written: Result.succeed([saved]), frames: Result.fail(canvasRefusal) },
        ]);
        const { call } = yield* open({ client: { act: ({ steps }) => Ref.modify(replies, ([reply, ...rest]) => [{ ...proved(steps, { proof: 'delivered' }), ...reply }, rest]) } });
        yield* call('applications', opening);
        const { value, content } = yield* call('act', { steps: [{ key: 'return' }, { key: 'a' }], record: true, observe: ['files'] });
        assert.deepStrictEqual(value['written'], [saved.href]);
        assert.strictEqual(content.filter(({ type }) => type === 'image').length, 1);
        assert.deepStrictEqual(value['unreadable'], [refusalOf(unreadable).$error, refusalOf(canvasRefusal).$error]);
        assert.deepStrictEqual(value['recordingGaps'], [{ steps: [1], reason: 'noFrames' }]);
    }),
);

it.effect('reports the step it is about to run to a client that asks for progress', () =>
    Effect.gen(function* () {
        const { call, client } = yield* open({ client: { act: ({ steps }) => Effect.succeed(proved(steps, { proof: 'delivered' })) } });
        const { handle } = yield* call('applications', opening);
        yield* client.callTool({ name: 'act', arguments: { handle, steps: [{ key: 'a' }, { key: 'return' }, { key: 'b' }] }, _meta: { progressToken: 'run' } });
        assert.deepStrictEqual(Array.map(yield* Queue.clear(client.notifications), Struct.pick(['method', 'payload'])), [
            { method: 'notifications/progress', payload: { progressToken: 'run', progress: 0, total: 3, message: 'step 1 of 3' } },
            { method: 'notifications/progress', payload: { progressToken: 'run', progress: 2, total: 3, message: 'step 3 of 3' } },
        ]);
    }),
);

it.effect('records a run whose file is named, whether or not it is asked to record', () =>
    Effect.gen(function* () {
        const recorded = yield* Ref.make<readonly unknown[]>([]);
        const hidden = Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [] });
        const { call } = yield* open({
            client: {
                act: ({ steps, record }) => Ref.updateAndGet(recorded, Array.append(record?.movie?.href)).pipe(
                    Effect.map((requests) => ({ ...proved(steps, { proof: 'delivered' }), ...(requests.length === 2 && { frames: Result.succeed([]), state: hidden }) })),
                ),
            },
        });
        yield* call('applications', opening);
        const { value } = yield* call('act', { steps: [{ key: 'return' }, { key: 'a' }, { key: 'escape' }, { key: 'b' }], record: false, movie: '/synthetic/run.mov' });
        assert.deepStrictEqual(yield* Ref.get(recorded), ['file:///synthetic/run.mov', 'file:///synthetic/run-1.mov', undefined]);
        assert.deepStrictEqual(value['recordingGaps'], [{ steps: [0], reason: 'noFrames' }, { steps: [1, 2], reason: 'noFrames' }, { steps: [3], reason: 'noSource' }]);
        assertUndefined(value['movies']);
        assertUndefined(value['frames']);
    }),
);

it.effect.each([
    { steps: [{ pointer: bound, path: [[150, 245]], in: window.number, space: 'screen' }], source: { _tag: 'windows', numbers: [window.number] } },
    { steps: [{ at: bound }], source: { _tag: 'element', ref: bound } },
    { steps: [{ at: 59 }], source: { _tag: 'windows', numbers: [window.number] } },
] as const)('records $steps using $source._tag', ({ steps, source }) =>
    Effect.gen(function* () {
        const requested = yield* Ref.make<readonly unknown[]>([]);
        const { call } = yield* open({ client: { act: (request) => Ref.update(requested, Array.append(request.record?.source)).pipe(Effect.as(proved(request.steps, { proof: 'delivered' }))) } });
        yield* call('applications', opening);
        yield* call('act', { steps, record: true });
        assert.deepStrictEqual(yield* Ref.get(requested), [source]);
    }),
);

it.effect('sends a reference number no read printed as it stands', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { call } = yield* open({ read: () => Effect.succeed({ sequence: 1, elements: [container(1, 'main', { title: 'Notes', children: [] })] }), client: { act: ({ steps }) => Ref.update(requests, Array.append(steps)).pipe(Effect.as(proved(steps, { proof: 'value' }))) } });
        yield* call('applications', opening);
        yield* call('act', { steps: [{ at: 59, to: 'Hello' }] });
        assert.deepStrictEqual(yield* Ref.get(requests), [[{ _tag: 'press', at: 59, to: 'Hello' }]]);
    }),
);

it.effect('starts a plain press at the route remembered for its control, and learns one from a plain press alone', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const map = new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main: entry('Canvas', { save: { ...storedControl('Save'), route: { passed: 'window', failed: [] } }, export: storedControl('Export') }) } });
        const main = container(1, 'main', { title: 'Canvas', children: [control(2, 'save', { text: 'Save' }), control(3, 'export', { text: 'Export' })] });
        const { call, run } = yield* open({
            map,
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [main] : [] }),
            client: { act: ({ steps }) => Ref.update(requests, Array.append(steps)).pipe(Effect.as(proved(steps, { proof: 'accepted', route: { _tag: 'window', number: window.number } }))) },
        });
        const learned = run(InterfaceMaps.use(({ use }) => use(instance, Struct.get('get')))).pipe(Effect.map(({ value }) => value.route({ container: 'main', control: 'export' })));
        yield* call('applications', opening);
        yield* call('act', { steps: [{ at: 2 }] });
        yield* call('act', { steps: [{ at: 2, action: 'AXShowMenu' }] });
        yield* call('act', { steps: [{ at: 3, action: 'AXShowMenu' }] });
        assert.deepStrictEqual(yield* Ref.get(requests), [[{ _tag: 'press', at: 2, from: 'window' }], [{ _tag: 'press', at: 2, action: 'AXShowMenu' }], [{ _tag: 'press', at: 3, action: 'AXShowMenu' }]]);
        assert.deepStrictEqual(yield* learned, Option.none());
        yield* call('act', { steps: [{ at: 3 }] });
        assert.deepStrictEqual(yield* learned, Option.some('window'));
    }),
);

it.effect('opens what hides a remembered control first, names the step that blocked it, and sends nothing after a step left unanswered', () =>
    Effect.gen(function* () {
        const batches = yield* Ref.make<readonly unknown[]>([]);
        const map = new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main: entry('Canvas', { prefs: storedControl('Preferences') }), prefs: entry('Preferences', { apply: storedControl('Apply') }, { openers: [{ container: 'main', control: 'prefs' }] }) } });
        const main = container(1, 'main', { title: 'Canvas', children: [control(10, 'prefs', { text: 'Preferences' })] });
        const { call } = yield* open({
            map,
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [main] : [] }),
            client: {
                intern: ({ locators }) => Effect.succeed(locators.map((locator) => (locator === 'apply' ? 20 : 99))),
                act: ({ steps }) => Ref.update(batches, Array.append(steps)).pipe(Effect.as({ outcomes: steps.map((_, index) => Result.succeed(Action.StepOutcome.make(index === 0 ? { proof: 'unanswered' } : { proof: 'skipped', blockedBy: 0 }))), state: instance.state, released: [] })),
            },
        });
        yield* call('applications', opening);
        const { value } = yield* call('act', { steps: [{ at: 'Preferences > Apply' }, { key: 'a' }] });
        assert.deepStrictEqual(yield* Ref.get(batches), [
            [
                { _tag: 'press', at: 10 },
                { _tag: 'press', at: 20 },
            ],
        ]);
        assert.deepStrictEqual(value['steps'], [
            { index: 0, opener: true, outcome: { proof: 'unanswered' } },
            { index: 0, outcome: { proof: 'skipped', blockedBy: 0 } },
        ]);
        assert.deepStrictEqual(value['pressure'], { memory: { freePercentage: 61 } });
    }),
);

it.effect.each([
    { reply: 'draws', answer: Effect.succeed({ member: 'canvas', approximated: [] }), expected: { proof: 'accepted', route: { _tag: 'source', member: 'canvas', approximated: [] } } },
    { reply: 'refuses', answer: Effect.fail(canvasRefusal), expected: refusalOf(canvasRefusal) },
])('delivers a canvas pointer only once and returns the linked source’s outcome: $reply', ({ answer, expected }) =>
    Effect.gen(function* () {
        const operated = yield* Ref.make(0);
        const source = InterfaceSource.toolbar({
            activeTool: Effect.succeed({ id: 'brush', label: 'Brush' }),
            tools: Effect.succeed([{ id: 'brush', label: 'Brush' }]),
            selectTool: () => Effect.void,
            canvas: { view: Effect.succeedSome({ frame: window.frame, transform: [1, 0, 0, 1, 0, 0] }), apply: () => operated.pipe(Ref.update(Number.increment), Effect.andThen(answer)) },
        });
        const { call } = yield* open({
            toolkit: { source: () => Effect.succeedSome(source) },
            read: () => Effect.succeed({ sequence: 1, elements: [] }),
            client: {
                intern: ({ locators }) => Effect.succeed(locators.map((_, index) => 50 + index)),
                capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }),
                act: ({ steps, record }) => Effect.succeed({ ...proved(steps, { proof: 'delivered' }), ...(record !== undefined && { frames: Result.succeed([frame]) }) }),
            },
        });
        yield* call('applications', opening);
        yield* call('view');
        const { value, content } = yield* call('act', { steps: [{ key: 'a' }, { pointer: [25, 60] }], record: true });
        assert.strictEqual(yield* Ref.get(operated), 1);
        assert.strictEqual(content.filter(({ type }) => type === 'image').length, 1);
        assert.deepStrictEqual(value['steps'], [{ index: 0, outcome: { proof: 'delivered' } }, { index: 1, outcome: expected }]);
        assert.deepStrictEqual(value['recordingGaps'], [{ steps: [1], reason: 'linkedSource' }]);
    }),
);
