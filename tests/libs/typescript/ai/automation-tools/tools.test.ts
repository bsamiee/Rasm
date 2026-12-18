import { assert, it } from '@effect/vitest';
import { Act } from '@rasm/automation-tools/handlers/act';
import { Applications } from '@rasm/automation-tools/handlers/applications';
import { Inspect } from '@rasm/automation-tools/handlers/inspect';
import { View } from '@rasm/automation-tools/handlers/view';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { Duration, Effect, Record, Result, Schema } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, frame, installation, instance, open, window } = SyntheticApplication;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeView = Schema.decodeUnknownEffect(Tools.viewWithObject.parametersSchema);
const decodeAct = Schema.decodeUnknownEffect(Tools.act.parametersSchema);
const decodeInspect = Schema.decodeUnknownEffect(Tools.inspect.parametersSchema);
const decodeJson = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.JsonObject));
const drawing = Effect.fnUntraced(function* (client: NonNullable<Parameters<typeof open>[0]>['client'] = {}) {
    const main = container(1, '["AXWindow","Canvas"]', { title: 'Canvas', window: window.number, children: [control(2, '["AXWindow","Canvas","AXButton"]', { text: 'Fill', positional: true, frame: window.frame })] });
    const application = yield* open({ read: (scope) => Effect.succeed(scope._tag === 'menus' ? { sequence: 0, elements: [] } : { sequence: 1, elements: [main] }), client });
    yield* application.run(Target.set({ row: installation, instance: instance.instance }));
    return application;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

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
    { given: { steps: [] }, label: 'empty steps' },
    { given: { steps: [{ pointer: [1] }] }, label: '1-element pointer sample' },
    { given: { steps: [{ pointer: [1, 2, 3, 4] }] }, label: '4-element pointer sample' },
    { given: { steps: [{ pointer: [1, 2, 3, 4, 5, 6] }] }, label: '6-element pointer sample' },
    { given: { steps: [{ modifiers: [], hold: 50 }] }, label: 'empty hold modifiers' },
])('rejects invalid act input ($label)', ({ given }) => decodeAct(given).pipe(Effect.flip, Effect.asVoid));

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

it.effect.each([
    { state: 'nominal', reading: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_NORMAL', freePercentage: 61 }, thermal: 'kOSThermalPressureLevelNominal', advisory: { user: 'kIOSystemLoadAdvisoryLevelOK', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: false }, expected: { memory: { freePercentage: 61 } } },
    {
        state: 'degraded',
        reading: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 14 }, thermal: 'kOSThermalPressureLevelHeavy', advisory: { user: 'kIOSystemLoadAdvisoryLevelBad', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: true },
        expected: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 14 }, thermal: 'kOSThermalPressureLevelHeavy', advisory: { user: 'kIOSystemLoadAdvisoryLevelBad' }, lowPowerMode: true },
    },
] as const)('shows of a $state pressure reading only what departs from nominal', ({ reading, expected }) =>
    Effect.gen(function* () {
        const { pressure } = yield* Effect.flatMap(Schema.encodeEffect(Schema.fromJsonString(Tools.applications.successSchema))({ pressure: Result.succeed(reading) }), decodeJson);
        assert.deepStrictEqual(pressure, expected);
    }),
);

it.effect.each([{}, { find: 'Fill' }])('omits _tag, locator, and positional while flattening plain labels and scalar values for %j', (given) =>
    Effect.gen(function* () {
        const main = container(1, '["AXWindow","Canvas"]', {
            title: 'Canvas',
            window: window.number,
            children: [
                control(2, '["AXWindow","Canvas","AXButton"]', { text: 'Fill', positional: true, frame: window.frame, value: { _tag: 'text', value: 'solid' } }),
                control(3, '["AXWindow","Canvas","AXCheckBox"]', { text: 'Fill Alpha', label: { text: 'Fill Alpha', source: 'recognized' }, kind: 'toggle', value: { _tag: 'bool', value: true } }),
            ],
        });
        const { run } = yield* open({ read: (scope) => Effect.succeed(scope._tag === 'menus' ? { sequence: 0, elements: [] } : { sequence: 1, elements: [main] }) });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Inspect.run(given));
        const shown = yield* Schema.encodeEffect(Schema.fromJsonString(Tools.inspect.successSchema))(value);
        assert.deepStrictEqual(
            ['"label":"Fill"', '"value":"solid"', '{"text":"Fill Alpha","source":"recognized"}', '"value":true', '"_tag"', '"locator"', '"positional"'].map((text) => shown.includes(text)),
            [true, true, true, true, false, false, false],
        );
    }),
);

it.effect('hides the locator of the clipboard an act observes, its content kept', () =>
    Effect.gen(function* () {
        const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
        const { run } = yield* drawing({ act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'accepted' }))], state: instance.state, pasteboard: Result.succeed(pasteboard), released: [] }) });
        const { value } = yield* run(Act.run(yield* decodeAct({ steps: [{ at: 2 }], observe: ['pasteboardText'] })));
        const shown = yield* Effect.flatMap(Schema.encodeEffect(Schema.fromJsonString(Tools.act.successSchema))(value), decodeJson);
        assert.deepStrictEqual(shown['pasteboard'], { types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
    }),
);

it.effect('leaves out launch facts and duplicate instances of an application already running, and elements of a view that opened no menu', () =>
    Effect.gen(function* () {
        const { run } = yield* drawing({ capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }) });
        const opened = yield* run(Applications.run({ action: 'open', application: instance.instance }));
        const viewed = yield* run(View.run({ of: 2, frames: 6 }));
        const shown = yield* Effect.all([Effect.flatMap(Schema.encodeEffect(Schema.fromJsonString(Tools.applications.successSchema))(opened.value), decodeJson), Effect.flatMap(Schema.encodeEffect(Schema.fromJsonString(Tools.view.successSchema))(viewed.value), decodeJson)]);
        assert.deepStrictEqual([shown[0]['target'], Record.has(shown[0], 'launched'), Record.has(shown[0], 'instances'), Record.has(shown[1], 'captures'), Record.has(shown[1], 'elements')], [instance.instance, false, false, true, false]);
    }),
);
