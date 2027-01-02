import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { assert, it } from '@effect/vitest';
import { assertUndefined } from '@effect/vitest/utils';
import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { Array, DateTime, Effect, Number, Option, Queue, Ref, Result, Schema, Struct } from 'effect';
import { RpcClientError } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFrames = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ markers: Schema.Array(Schema.Json) })));
const decodeSteps = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ index: Schema.Int, outcome: Schema.Struct({ proof: Schema.optionalKey(Schema.String), $error: Schema.optionalKey(Schema.Struct({ reason: Schema.String })) }) })));

const sentAs = Action.Step.match({ key: ({ key, edge, at }): readonly unknown[] => [key, edge, at], pointer: ({ pointer, edge, by }) => [pointer, edge, by], press: ({ at }) => [at], hold: Struct.get('modifiers') });

const settledAs = (steps: unknown) =>
    Effect.map(
        decodeSteps(steps),
        Array.map(({ index, outcome: { proof, $error } }) => [index, proof ?? $error?.reason]),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, entry, frame, instance, open, storedControl, window, withSupervisor } = FakeApplication;

const bound = { session: '550e8400-e29b-41d4-a716-446655440000', slot: 1 } as const;
const canvasRefusal = AutomationError.of({ _tag: 'notOpen' }, 'canvas');
const drawn = { member: 'canvas', approximated: [] };
const opening = { action: 'open', application: instance.instance } as const;
const partialDelivery = { inputDelivery: { posted: 4, processReceipt: false, receivedEvent: 2, uncertain: true }, observationFailure: AutomationError.of({ _tag: 'unansweredMayHaveRun' }, 'event receipt') };
const preferences = new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main: entry('Canvas', { prefs: storedControl('Preferences') }), prefs: entry('Preferences', { apply: storedControl('Apply') }, { openers: [{ container: 'main', control: 'prefs' }] }) } });

const proved = (steps: readonly unknown[], outcome: Parameters<typeof Action.StepOutcome.make>[0]) => ({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make(outcome))), state: instance.state, released: [] });
const refusalOf = ({ reason, message }: AutomationError) => ({ $error: { _tag: 'AutomationError', reason: reason._tag, values: [], message } });

const holding = Effect.fnUntraced(function* (toolkit?: NonNullable<Parameters<typeof open>[0]>['toolkit']) {
    const batches = yield* Ref.make<readonly Pick<Action, 'steps' | 'through'>[]>([]);
    const { call } = yield* open({
        toolkit,
        map: preferences,
        read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: [control(3, 'save', { text: 'Save' }), control(10, 'prefs', { text: 'Preferences' })] })] : [] }),
        client: { intern: ({ locators }) => Effect.succeed(locators.map((_, position) => 50 + position)), act: (request) => Ref.update(batches, Array.append(Struct.pick(request, ['steps', 'through']))).pipe(Effect.as(proved(request.steps, { proof: 'delivered' }))) },
    });
    yield* call('applications', opening);
    return {
        batches: Ref.get(batches),
        requests: Effect.map(
            Ref.get(batches),
            Array.map(({ steps }) => steps.map((step) => sentAs(step))),
        ),
        act: (steps: readonly Schema.Json[], options: Schema.JsonObject = {}) => Effect.flatMap(call('act', { steps, ...options }), ({ value }) => settledAs(value['steps'])),
    };
});

const sketchpad = <E = never>(apply: Effect.Effect<{ readonly member: string; readonly approximated: readonly string[] }, E>, selectTool: Effect.Effect<void> = Effect.void) =>
    InterfaceSource.toolbar({
        activeTool: Effect.succeed({ id: 'brush', label: 'Brush' }),
        tools: Effect.succeed([
            { id: 'brush', label: 'Brush' },
            { id: 'pencil', label: 'Pencil' },
        ]),
        selectTool: () => selectTool,
        canvas: { view: Effect.succeedSome({ frame: window.frame, transform: [1, 0, 0, 1, 0, 0] }), apply: () => apply },
    });

// --- [TESTS] ---------------------------------------------------------------------------

// --- [STEPS]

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

it.effect.each([
    { loss: 'its connection closed', reply: Effect.fail(new RpcClientError.RpcClientError({ reason: new Socket.SocketCloseError({ code: 1006 }) })), reason: 'unansweredMayHaveRun' },
    { loss: 'it cannot be read', reply: Schema.decodeUnknownEffect(Action.Outcome)({ outcomes: 0 }).pipe(Effect.orDie, Effect.asVoid), reason: 'unansweredMayHaveRun' },
    { loss: 'it holds no outcome of them', reply: Effect.void, reason: 'invalidReply' },
])('keeps the first reply whole where the second is lost ($loss), fails each step of the second, and sends nothing again or after it', ({ reply, reason }) =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (readonly unknown[])[]>([]);
        const saved = new URL('file:///synthetic/saved.sketch');
        const { call } = yield* open({
            client: {
                act: ({ steps }) =>
                    Ref.updateAndGet(requests, Array.append(steps.map((step) => step._tag === 'key' && step.key))).pipe(
                        Effect.map(({ length }) => (length === 1 ? { ...proved(steps, { proof: 'delivered' }), written: Result.succeed([saved]), frames: Result.succeed([frame]), released: [canvasRefusal] } : proved(reason === 'invalidReply' ? [] : steps, { proof: 'accepted' }))),
                    ),
            },
            updateClient: (client) => ({ ...client, act: (request, options) => client.act(request, options).pipe(Effect.tap(() => Effect.flatMap(Ref.get(requests), ({ length }) => (length === 2 ? reply : Effect.void)))) }),
        });
        yield* call('applications', opening);
        const { value, content } = yield* call('act', { steps: [{ key: 'return' }, { key: 'a' }, { key: 'escape' }, { key: 'b' }], movie: '/synthetic/run.mov', observe: ['files'] });
        assert.deepStrictEqual(yield* Ref.get(requests), [['return'], ['a', 'escape']]);
        assert.deepStrictEqual(yield* settledAs(value['steps']), [
            [0, 'delivered'],
            [1, reason],
            [2, reason],
        ]);
        assert.deepStrictEqual(Struct.pick(value, ['written', 'movies', 'released', 'recordingGaps']), { written: [saved.href], movies: ['file:///synthetic/run.mov'], released: [refusalOf(canvasRefusal).$error], recordingGaps: [{ steps: [1, 2], reason: 'noFrames' }] });
        assert.strictEqual(content.filter(({ type }) => type === 'image').length, 1);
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
        const { call } = yield* open({ client: { act: ({ steps, record }) => Ref.updateAndGet(recorded, Array.append(record?.movie?.href)).pipe(Effect.map((requests) => ({ ...proved(steps, { proof: 'delivered' }), ...(requests.length === 2 && { frames: Result.succeed([]), state: hidden }) }))) } });
        yield* call('applications', opening);
        const { value } = yield* call('act', { steps: [{ key: 'return' }, { key: 'a' }, { key: 'escape' }, { key: 'b' }], record: false, movie: '/synthetic/run.mov' });
        assert.deepStrictEqual(yield* Ref.get(recorded), ['file:///synthetic/run.mov', 'file:///synthetic/run-1.mov', undefined]);
        assert.deepStrictEqual(value['recordingGaps'], [
            { steps: [0], reason: 'noFrames' },
            { steps: [1, 2], reason: 'noFrames' },
            { steps: [3], reason: 'noSource' },
        ]);
        assertUndefined(value['movies']);
        assertUndefined(value['frames']);
    }),
);

it.effect.each([
    { steps: [{ pointer: bound, path: [[150, 245]], in: window.number, space: 'screen' }], source: { _tag: 'windows', numbers: [window.number] }, options: { showsCursor: false, showMouseClicks: true, maxFrameRate: 30 } },
    { steps: [{ at: bound }], source: { _tag: 'element', ref: bound }, options: { showMouseClicks: false } },
    { steps: [{ at: 59 }], source: { _tag: 'windows', numbers: [window.number] }, options: undefined },
] as const)('records $steps using $source._tag', ({ steps, source, options }) =>
    Effect.gen(function* () {
        const requested = yield* Ref.make<readonly Action['record'][]>([]);
        const { call } = yield* open({ client: { act: (request) => Ref.update(requested, Array.append(request.record)).pipe(Effect.as(proved(request.steps, { proof: 'delivered' }))) } });
        yield* call('applications', opening);
        yield* call('act', { steps, record: options ?? true });
        assert.deepStrictEqual(
            (yield* Ref.get(requested)).map((record) => record && Struct.omit(record, ['longestSide', 'keyFrameLimit'])),
            [{ source, ...options }],
        );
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

it.effect('maps pointer pixels through the recovered control’s own window and honors an explicit window root', () =>
    Effect.gen(function* () {
        const copy = {
            ...window,
            number: 8,
            container: 2,
            frame: [
                [600, 400],
                [240, 160],
            ] as const,
        };
        const state = Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows: [window, copy] });
        const original = Instance.Watched.make(Struct.assign(instance, { state }));
        const replacement = Instance.Watched.make(Struct.assign(original, { referenceScope: '00000000-0000-4000-8000-000000000043' }));
        const [session, requests] = yield* Effect.all([Ref.make(original), Ref.make<readonly unknown[]>([])]);
        const { call, list } = yield* open({
            running: [original],
            read: () => Effect.map(Ref.get(session), (current) => ({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', window: 7, children: [] }), container(2, 'copy', { title: 'Copy', window: 8, children: [control(current === original ? 7 : 12, 'draw', { text: 'Draw' })] })] })),
            client: {
                watch: () => Ref.get(session),
                intern: ({ locators }) => Effect.succeed(locators.map((locator) => (locator === 'draw' ? 12 : 99))),
                capture: ({ source }) => Effect.succeed({ frames: [Result.succeed(source._tag === 'windows' && source.numbers[0] === 8 ? { ...frame, frame: copy.frame, windows: [8] } : frame)] }),
                act: ({ steps }) => Ref.update(requests, Array.append(steps)).pipe(Effect.as({ ...proved(steps, { proof: 'delivered' }), state })),
            },
        });
        yield* call('applications', opening);
        yield* call('inspect');
        yield* Ref.set(session, replacement);
        yield* list([replacement]);
        const exact = { _tag: 'window', id: 7 };
        yield* call('view', { of: exact });
        yield* call('view', { of: 8 });
        yield* call('act', {
            steps: [
                { pointer: { at: [25, 30], pressure: 0.25, rotation: 15 }, path: [{ at: [26, 31], tilt: [-1, 1] }], stylus: { pointingDevice: 'pen' }, in: 7 },
                { pointer: [25, 30], in: exact },
            ],
        });
        assert.deepStrictEqual(yield* Ref.get(requests), [
            [{ _tag: 'pointer', pointer: { at: [650, 460], pressure: 0.25, rotation: 15 }, windows: [8], path: [{ at: [652, 462], tilt: [-1, 1] }], stylus: { pointingDevice: 'pen' }, modifiers: [] }],
            [{ _tag: 'pointer', pointer: { at: [150, 260] }, windows: [7], path: [], modifiers: [] }],
        ]);
    }),
);

it.effect('reads again after a press its own container and each one opened since the last read, and none opened or closed before that read', () =>
    withSupervisor(function* (settle) {
        const [during, scopes] = yield* Effect.all([Ref.make(Effect.void), Ref.make<readonly unknown[]>([])]);
        const elements = [container(1, 'main', { title: 'Canvas', children: [control(2, 'add', { text: 'Add' })] }), container(3, 'layers', { title: 'Layers', children: [] })];
        const { call, publish } = yield* open({ read: (scope) => Ref.update(scopes, Array.append(scope)).pipe(Effect.as({ sequence: 5, elements: scope._tag === 'application' ? elements : [] })), client: { act: ({ steps }) => Effect.as(Effect.flatten(Ref.get(during)), proved(steps, { proof: 'accepted' })) } });
        const happen = (sequence: number, change: InstanceEvent['change']) => publish(InstanceEvent.make({ instance: instance.instance, sequence, at: DateTime.makeUnsafe(sequence * 1000), change }));
        const opened = (ref: number) => ({ _tag: 'opened', container: ref, kind: 'window', buttons: [], text: [] }) as const;
        yield* call('applications', opening);
        yield* Ref.set(scopes, []);
        yield* Ref.set(during, Effect.andThen(Effect.all([happen(3, { _tag: 'closed', container: 1, kind: 'window' }), happen(4, opened(3)), happen(8, opened(4))]), settle));
        yield* call('act', { steps: [{ at: 2 }] });
        assert.sameDeepMembers(
            [...(yield* Ref.get(scopes))],
            [
                { _tag: 'container', ref: 1 },
                { _tag: 'container', ref: 4 },
            ],
        );
    }),
);

it.effect('starts a plain press at the route remembered for its control, and learns one from a plain press alone', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const map = new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main: entry('Canvas', { save: { ...storedControl('Save'), routes: [[null, { passed: 'window', failed: [] }]] }, export: storedControl('Export') }) } });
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

it.effect('reports a route it could not store beside the press that proved it, and learns that route from a later press', () =>
    Effect.gen(function* () {
        const presses = yield* Ref.make<readonly unknown[]>([]);
        const map = new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main: entry('Canvas', { export: storedControl('Export') }) } });
        const { call, run, folder } = yield* open({
            map,
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: [control(3, 'export', { text: 'Export' })] })] : [] }),
            client: { act: ({ steps }) => Ref.update(presses, Array.append(steps)).pipe(Effect.as(proved(steps, { proof: 'accepted', route: { _tag: 'window', number: window.number } }))) },
        });
        const learned = Effect.map(run(InterfaceMaps.use(({ use }) => use(instance, Struct.get('get')))), ({ value }) => value.route({ container: 'main', control: 'export' }));
        const database = yield* Effect.acquireDisposable(Effect.sync(() => new DatabaseSync(join(folder, 'map.sqlite'))));
        yield* call('applications', opening);
        database.exec('ALTER TABLE containers RENAME TO hidden');
        const { value } = yield* call('act', { steps: [{ at: 3 }] });
        database.exec('ALTER TABLE hidden RENAME TO containers');
        assert.deepStrictEqual(value['steps'], [{ index: 0, outcome: { proof: 'accepted', route: { _tag: 'window', number: 7 } } }]);
        assert.deepStrictEqual(yield* Ref.get(presses), [[{ _tag: 'press', at: 3 }]]);
        assert.deepStrictEqual(yield* learned, Option.none());
        const errors = yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ message: Schema.String })))(value['unreadable']);
        assert.strictEqual(errors.length, 1);
        const fresh = yield* open({ folder });
        const stored = yield* fresh.run(InterfaceMaps.use(({ use }) => use(instance, Struct.get('get'))));
        assert.deepStrictEqual(stored.value.route({ container: 'main', control: 'export' }), Option.none());
        const again = yield* call('act', { steps: [{ at: 3 }] });
        assertUndefined(again.value['unreadable']);
        assert.deepStrictEqual(yield* learned, Option.some('window'));
        assert.deepStrictEqual(yield* Ref.get(presses), [[{ _tag: 'press', at: 3 }], [{ _tag: 'press', at: 3 }]]);
    }),
);

it.effect.each([
    { case: 'carries another number', children: [control(2, 'edit', { text: 'Edit' }), control(8, 'view', { text: 'View' })], sent: [[8]], settled: 'accepted' },
    { case: 'is gone', children: [control(2, 'edit', { text: 'Edit' })], sent: [], settled: 'notOpen' },
    { case: 'has an ambiguous locator', children: [control(2, 'edit', { text: 'Edit' }), control(8, 'view', { text: 'View' }), control(9, 'view', { text: 'View' })], sent: [], settled: 'notOpen' },
    { case: 'has a different reference from the one interned', children: [control(2, 'edit', { text: 'Edit' }), control(9, 'view', { text: 'View' })], sent: [], settled: 'notOpen' },
])('reaches by a number it showed that control alone once another session numbers the interface anew, where the control $case', ({ children, sent, settled }) =>
    Effect.gen(function* () {
        const replacement = Instance.Watched.make(Struct.assign(instance, { referenceScope: '00000000-0000-4000-8000-000000000043' }));
        const [session, requests] = yield* Effect.all([Ref.make({ watched: instance, children: [control(2, 'view', { text: 'View' })] }), Ref.make<readonly (readonly unknown[])[]>([])]);
        const { call, list } = yield* open({
            read: () => Effect.map(Ref.get(session), (current) => ({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: current.children })] })),
            client: { watch: () => Effect.map(Ref.get(session), Struct.get('watched')), intern: ({ locators }) => Effect.succeed(locators.map(() => 8)), act: ({ steps }) => Ref.update(requests, Array.appendAll(steps.map((step) => sentAs(step)))).pipe(Effect.as(proved(steps, { proof: 'accepted' }))) },
        });
        yield* call('applications', opening);
        yield* call('inspect');
        yield* Ref.set(session, { watched: replacement, children });
        yield* list([replacement]);
        const { value } = yield* call('act', { steps: [{ at: 2 }] });
        assert.deepStrictEqual<unknown>([yield* Ref.get(requests), yield* settledAs(value['steps'])], [sent, [[0, settled]]]);
    }),
);

it.effect('opens what hides a remembered control first, names the step that blocked it, and sends nothing after a step left unanswered', () =>
    Effect.gen(function* () {
        const batches = yield* Ref.make<readonly unknown[]>([]);
        const main = container(1, 'main', { title: 'Canvas', children: [control(10, 'prefs', { text: 'Preferences' })] });
        const { call } = yield* open({
            map: preferences,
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
    { reply: 'draws', answer: Effect.succeed(drawn), expected: { proof: 'accepted', route: { _tag: 'source', ...drawn } } },
    { reply: 'refuses', answer: Effect.fail(canvasRefusal), expected: refusalOf(canvasRefusal) },
])('delivers a canvas pointer only once and returns the linked source’s outcome: $reply', ({ answer, expected }) =>
    Effect.gen(function* () {
        const operated = yield* Ref.make(0);
        const { call } = yield* open({
            toolkit: { source: () => Effect.succeedSome(sketchpad(operated.pipe(Ref.update(Number.increment), Effect.andThen(answer)))) },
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
        assert.deepStrictEqual(value['steps'], [
            { index: 0, outcome: { proof: 'delivered' } },
            { index: 1, outcome: expected },
        ]);
        assert.deepStrictEqual(value['recordingGaps'], [{ steps: [1], reason: 'linkedSource' }]);
    }),
);

// --- [HOLDS]

it.effect.each([
    { release: 'by its original address', address: { at: 'Preferences > Apply' } },
    { release: 'by its resolved target', address: { at: 50 } },
    { release: 'without an address', address: {} },
] as const)('pairs text and key edges of a literal tab $release without reopening the menu', ({ address }) =>
    Effect.gen(function* () {
        const { act, batches } = yield* holding();
        yield* act(
            [
                { text: '\t', at: 'Preferences > Apply', edge: 'down', from: 'window' },
                { key: '\t', ...address, edge: 'up', from: 'window' },
            ],
            { through: 'window' },
        );
        assert.deepStrictEqual<unknown>(yield* batches, [
            {
                through: 'window',
                steps: [
                    { _tag: 'press', at: 10 },
                    { _tag: 'key', text: '\t', at: 50, edge: 'down', from: 'window', modifiers: [] },
                    { _tag: 'key', key: '\t', edge: 'up', from: 'window', modifiers: [] },
                ],
            },
        ]);
    }),
);

it.effect.each([
    {
        release: 'a character spelled another way, its target left out',
        steps: [
            { key: 'é', at: 3, edge: 'down' },
            { key: 'e\u0301', at: 3, edge: 'up' },
        ],
        sent: [
            [
                ['é', 'down', 3],
                ['e\u0301', 'up', undefined],
            ],
        ],
    },
    {
        release: 'a literal tab as a key of its own beside a held tab key',
        steps: [
            { key: 'tab', at: 3, edge: 'down' },
            { key: '\t', at: 3, edge: 'up' },
        ],
        sent: [
            [
                ['tab', 'down', 3],
                ['\t', 'up', 3],
            ],
        ],
    },
    {
        release: 'a literal tab alongside the physical tab key',
        steps: [
            { key: 48, at: 3, edge: 'down' },
            { key: '\t', at: 10, edge: 'up' },
            { key: 48, edge: 'up' },
        ],
        sent: [
            [
                [48, 'down', 3],
                ['\t', 'up', 10],
                [48, 'up', undefined],
            ],
        ],
    },
    {
        release: 'a button at a path without opening it again',
        steps: [
            { pointer: 'Preferences > Apply', edge: 'down' },
            { pointer: 'Preferences > Apply', edge: 'up' },
        ],
        sent: [[[10], [50, 'down', undefined], [50, 'up', undefined]]],
    },
    {
        release: 'a pixel scroll by [0, 0]',
        steps: [{ pointer: 3, by: [3, -8], edge: 'down' }, { pointer: 3, by: [0, 0], edge: 'up' }, { key: 'b' }],
        sent: [
            [
                [3, 'down', [3, -8]],
                [3, 'up', [0, 0]],
            ],
            [['b', undefined, undefined]],
        ],
    },
    {
        release: 'two pixel scrolls with different third axes',
        steps: [
            { pointer: 3, by: [3, -8, 1], edge: 'down' },
            { pointer: 10, by: [3, -8, 2], edge: 'down' },
            { pointer: 3, by: [3, -8, 1], edge: 'up' },
            { pointer: 10, by: [3, -8, 2], edge: 'up' },
        ],
        sent: [
            [
                [3, 'down', [3, -8, 1]],
                [10, 'down', [3, -8, 2]],
                [3, 'up', [3, -8, 1]],
                [10, 'up', [3, -8, 2]],
            ],
        ],
    },
    {
        release: 'the modifiers of a buttonless hover',
        steps: [{ pointer: 3, button: 'none', edge: 'down', modifiers: ['shift'] }, { pointer: 10, button: 'none', edge: 'up' }, { key: 'b' }],
        sent: [
            [
                [3, 'down', undefined],
                [10, 'up', undefined],
            ],
            [['b', undefined, undefined]],
        ],
    },
    {
        release: 'the modifier a line scroll holds',
        steps: [{ pointer: 3, by: [0, 2], unit: 'line', edge: 'down', modifiers: ['shift'] }, { pointer: 3, by: [0, 2], unit: 'line', edge: 'up' }, { key: 'b' }],
        sent: [
            [
                [3, 'down', [0, 2]],
                [3, 'up', [0, 2]],
            ],
            [['b', undefined, undefined]],
        ],
    },
    {
        release: 'nothing between line scrolls holding no modifier',
        steps: [
            { pointer: 3, by: [0, 2], unit: 'line', edge: 'down' },
            { pointer: 3, by: [0, 2], unit: 'line', edge: 'up' },
        ],
        sent: [[[3, 'down', [0, 2]]], [[3, 'up', [0, 2]]]],
    },
])('releases $release', ({ steps, sent }) =>
    Effect.gen(function* () {
        const { act, requests } = yield* holding();
        yield* act(steps);
        assert.deepStrictEqual<unknown>(yield* requests, sent);
    }),
);

it.effect.each([
    {
        refused: 'a release at another target',
        steps: [
            { key: 'a', at: 3, edge: 'down' },
            { key: 'a', at: 10, edge: 'up' },
        ],
    },
    {
        refused: 'a release in a different reference slot',
        steps: [
            { key: 'a', at: bound, edge: 'down' },
            { key: 'a', at: { ...bound, slot: 2 }, edge: 'up' },
        ],
    },
    {
        refused: 'the same slot of a different session',
        steps: [
            { key: 'a', at: bound, edge: 'down' },
            { key: 'a', at: { ...bound, session: '550e8400-e29b-41d4-a716-446655440001' }, edge: 'up' },
        ],
    },
    {
        refused: 'a second press of the button it holds',
        steps: [
            { pointer: 3, edge: 'down' },
            { pointer: 3, edge: 'down' },
        ],
    },
    { refused: 'a press only the linked source runs', steps: [{ key: 'a', edge: 'down' }, { at: 'Pencil' }, { key: 'a', edge: 'up' }] },
])('sends what stands before a hold and none of it where it holds $refused', ({ steps }) =>
    Effect.gen(function* () {
        const selected = yield* Ref.make(0);
        const { act, requests } = yield* holding({ source: () => Effect.succeedSome(sketchpad(Effect.succeed(drawn), Ref.update(selected, Number.increment))) });
        assert.deepStrictEqual(yield* act([{ key: 'x' }, ...steps]), [
            [0, 'delivered'],
            [2, 'refused'],
        ]);
        assert.deepStrictEqual<unknown>([yield* requests, yield* Ref.get(selected)], [[[['x', undefined, undefined]]], 0]);
    }),
);

const stroke = { pointer: [150, 245], in: { _tag: 'window', id: 7 }, space: 'screen' } as const;

it.effect.each([
    {
        place: 'between the edges of a held key',
        steps: [{ key: 'a', edge: 'down' }, stroke, { key: 'a', edge: 'up' }],
        strokes: 0,
        sent: [
            [
                ['a', 'down', undefined],
                [{ at: [150, 245] }, undefined, undefined],
                ['a', 'up', undefined],
            ],
        ],
    },
    {
        place: 'between the edges of a Shift hover',
        steps: [{ pointer: 3, button: 'none', edge: 'down', modifiers: ['shift'] }, stroke, { pointer: 10, button: 'none', edge: 'up' }],
        strokes: 0,
        sent: [
            [
                [3, 'down', undefined],
                [{ at: [150, 245] }, undefined, undefined],
                [10, 'up', undefined],
            ],
        ],
    },
    {
        place: 'between the edges of a Shift line scroll',
        steps: [{ pointer: 3, by: [0, 2], unit: 'line', edge: 'down', modifiers: ['shift'] }, stroke, { pointer: 10, by: [0, 2], unit: 'line', edge: 'up' }],
        strokes: 0,
        sent: [
            [
                [3, 'down', [0, 2]],
                [{ at: [150, 245] }, undefined, undefined],
                [10, 'up', [0, 2]],
            ],
        ],
    },
    {
        place: 'after a line impulse during a pixel scroll',
        steps: [{ pointer: 3, by: [0, 2], edge: 'down' }, { pointer: 10, by: [0, 2], unit: 'line' }, stroke, { pointer: 3, by: [0, 0], edge: 'up' }],
        strokes: 0,
        sent: [
            [
                [3, 'down', [0, 2]],
                [10, undefined, [0, 2]],
                [{ at: [150, 245] }, undefined, undefined],
                [3, 'up', [0, 0]],
            ],
        ],
    },
    {
        place: 'after its release',
        steps: [{ key: 'a', edge: 'down' }, { key: 'a', edge: 'up' }, stroke],
        strokes: 1,
        sent: [
            [
                ['a', 'down', undefined],
                ['a', 'up', undefined],
            ],
        ],
    },
])('hands the linked source a stroke $place $strokes times', ({ steps, strokes, sent }) =>
    Effect.gen(function* () {
        const operated = yield* Ref.make(0);
        const { act, requests, batches } = yield* holding({ source: () => Effect.succeedSome(sketchpad(operated.pipe(Ref.update(Number.increment), Effect.as(drawn)))) });
        yield* act(steps);
        assert.deepStrictEqual<unknown>([yield* Ref.get(operated), yield* requests], [strokes, sent]);
        const native = (yield* batches).flatMap((batch) => batch.steps.filter((step) => step._tag === 'pointer' && Schema.is(Action.PointerInput.fields.pointer)(step.pointer)));
        assert.deepStrictEqual<unknown>(native, strokes === 0 ? [{ _tag: 'pointer', pointer: { at: [150, 245] }, path: [], windows: [7], modifiers: [] }] : []);
    }),
);
