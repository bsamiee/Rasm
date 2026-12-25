import { assert, it } from '@effect/vitest';
import { AutomationTools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { Duration, Effect, Result, Schema, Struct } from 'effect';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeView = Schema.decodeUnknownEffect(AutomationTools.tools.view.parametersSchema);
const decodeAct = Schema.decodeUnknownEffect(AutomationTools.tools.act.parametersSchema);
const decodeInspect = Schema.decodeUnknownEffect(AutomationTools.tools.inspect.parametersSchema);
const encodeApplications = Schema.encodeEffect(AutomationTools.tools.applications.successSchema);

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, frame, instance, open, window } = FakeApplication;
const canvas = container(1, '["AXWindow","Canvas"]', {
    title: 'Canvas',
    window: window.number,
    children: [
        control(2, '["AXWindow","Canvas","AXButton"]', { text: 'Fill', positional: true, frame: window.frame, value: { _tag: 'text', value: 'solid' } }),
        control(3, '["AXWindow","Canvas","AXCheckBox"]', { text: 'Fill Alpha', label: { text: 'Fill Alpha', source: 'recognized' }, kind: 'toggle', value: { _tag: 'bool', value: true } }),
    ],
});
const drawing = Effect.fnUntraced(function* (client: NonNullable<Parameters<typeof open>[0]>['client'] = {}) {
    const application = yield* open({ read: (scope) => Effect.succeed(scope._tag === 'menus' ? { sequence: 0, elements: [] } : { sequence: 1, elements: [canvas] }), client });
    return { ...application, opened: yield* application.call('applications', { action: 'open', application: instance.instance }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DECODING]

it.effect.each([
    { given: { duration: 300, annotations: true }, field: 'duration', reason: 'not taken with' },
    { given: { duration: 300, text: true }, field: 'duration', reason: 'not taken with' },
    { given: { duration: 300, of: 'object', id: 'rectangle' }, field: 'duration', reason: 'not taken with' },
    { given: { into: 'file:///synthetic/recording.mov' }, field: 'into', reason: 'takes duration' },
    { given: { of: 'document' }, field: 'id', reason: 'required with' },
    { given: { of: 'object' }, field: 'id', reason: 'required with' },
])('refuses a view with $given for the specific cross-field reason', ({ given, field, reason }) =>
    Effect.gen(function* () {
        const error = yield* Effect.flip(decodeView(given));
        assert.include(error.message, `["${field}"]`);
        assert.include(error.message, reason);
    }),
);

it.effect('refuses to record to a location that is no file', () =>
    Effect.gen(function* () {
        const error = yield* Effect.flip(decodeView({ duration: 300, into: 'https://example.com/clip.mov' }));
        assert.include(error.message, 'file URL');
    }),
);

it.effect.each([
    [0, 0, 0, 12],
    [0, 0, 11, 0],
    [0, 0, -5, 12],
])('rejects each invalid rectangle dimension: %j', (of) =>
    Effect.gen(function* () {
        const error = yield* Effect.flip(decodeView({ of }));
        assert.include(error.message, 'rectangle');
        assert.include(error.message, 'positive size');
    }),
);

it.effect('allows zero rectangle origin, positive dimensions and a timed recording with a file destination', () =>
    Effect.gen(function* () {
        const given = { of: [0, 0, 11, 12] as const, duration: 750, frames: 3, into: 'file:///synthetic/drawing.mov', annotations: false, text: false };
        const value = yield* decodeView(given);
        assert.deepStrictEqual(value, { ...given, duration: Duration.millis(750), into: new URL(given.into) });
    }),
);

it.effect.each([
    { given: { steps: [] }, label: 'empty steps', at: '["steps"]' },
    { given: { steps: [{ pointer: [1] }] }, label: '1-element pointer sample', at: '["steps"][0]["pointer"]' },
    { given: { steps: [{ pointer: [1, 2, 3, 4] }] }, label: '4-element pointer sample', at: '["steps"][0]["pointer"]' },
    { given: { steps: [{ pointer: [1, 2, 3, 4, 5, 6] }] }, label: '6-element pointer sample', at: '["steps"][0]["pointer"]' },
    { given: { steps: [{ modifiers: [], hold: 50 }] }, label: 'empty hold modifiers', at: '["steps"][0]["modifiers"]' },
])('rejects invalid act input ($label) at $at', ({ given, at }) =>
    Effect.gen(function* () {
        const error = yield* Effect.flip(decodeAct(given));
        assert.include(error.message, `at ${at}`);
    }),
);

it.effect.each([[1, 2] as const, [1, 2, 0.5] as const, [1, 2, 0.5, 0.1, -0.2] as const])('accepts valid pointer sample length: %j', (pointer) =>
    Effect.gen(function* () {
        const decoded = yield* decodeAct({ steps: [{ pointer }] });
        assert.deepStrictEqual(decoded.steps[0], { _tag: 'pointer', pointer, modifiers: [] });
    }),
);

it.effect('rejects non-positive wait bounds and decodes positive wait milliseconds into Duration', () =>
    Effect.gen(function* () {
        yield* Effect.flip(decodeInspect({ wait: 0 }));
        yield* Effect.flip(decodeInspect({ wait: -10 }));
        const accepted = yield* decodeInspect({ wait: 1 });
        assert.deepStrictEqual(accepted.wait, Duration.millis(1));
    }),
);

// --- [ENCODING]

it.effect.each([
    { state: 'nominal', reading: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_NORMAL', freePercentage: 61 }, thermal: 'kOSThermalPressureLevelNominal', advisory: { user: 'kIOSystemLoadAdvisoryLevelOK', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: false }, expected: { memory: { freePercentage: 61 } } },
    {
        state: 'degraded',
        reading: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 14 }, thermal: 'kOSThermalPressureLevelHeavy', advisory: { user: 'kIOSystemLoadAdvisoryLevelBad', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: true },
        expected: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 14 }, thermal: 'kOSThermalPressureLevelHeavy', advisory: { user: 'kIOSystemLoadAdvisoryLevelBad' }, lowPowerMode: true },
    },
] as const)('shows of a $state pressure reading only what departs from nominal', ({ reading, expected }) =>
    Effect.gen(function* () {
        const { pressure } = yield* encodeApplications({ pressure: Result.succeed(reading) });
        assert.deepStrictEqual(pressure, expected);
    }),
);

it.effect('leaves tag, locator and position out of an element, and flattens its plain label and scalar value, in a tree as in a search', () =>
    Effect.gen(function* () {
        const { call } = yield* drawing();
        const elements = [
            { ref: 2, kind: 'action', label: 'Fill', frame: window.frame, value: 'solid' },
            { ref: 3, kind: 'toggle', label: { text: 'Fill Alpha', source: 'recognized' }, value: true },
        ];
        assert.deepStrictEqual((yield* call('inspect')).value, { tree: { sequence: 1, elements: [{ ref: 1, kind: 'window', title: 'Canvas', window: 7, children: elements }] } });
        assert.deepStrictEqual((yield* call('inspect', { find: 'Fill' })).value['items'], elements);
    }),
);

it.effect('hides the locator of the clipboard an act observes, its content kept', () =>
    Effect.gen(function* () {
        const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
        const { call } = yield* drawing({ act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'accepted' }))], state: instance.state, pasteboard: Result.succeed(pasteboard), released: [] }) });
        const { value } = yield* call('act', { steps: [{ at: 2 }], observe: ['pasteboardText'] });
        assert.deepStrictEqual(value['pasteboard'], { types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
    }),
);

it.effect('leaves out launch facts of an application already running, and elements of a view that opened no menu', () =>
    Effect.gen(function* () {
        const { call, opened } = yield* drawing({ capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }) });
        assert.deepStrictEqual(new Set(Struct.keys(opened.value)), new Set(['target', 'tree']));
        assert.deepStrictEqual(Struct.keys((yield* call('view', { of: 2 })).value), ['captures']);
    }),
);
