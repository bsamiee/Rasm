import { assert, it } from '@effect/vitest';
import { act } from '@rasm/automation-tools/handlers/act';
import { applications } from '@rasm/automation-tools/handlers/applications';
import { inspect } from '@rasm/automation-tools/handlers/inspect';
import { view } from '@rasm/automation-tools/handlers/view';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { Duration, Effect, Result, Schema } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeView = Schema.decodeUnknownEffect(Tools.view(true).parametersSchema);
const decodeAct = Schema.decodeUnknownEffect(Tools.act.parametersSchema);
const decodeInspect = Schema.decodeUnknownEffect(Tools.inspect.parametersSchema);
const encodeApplications = Schema.encodeEffect(Tools.applications.successSchema);
const encodeView = Schema.encodeEffect(Tools.view(false).successSchema);
const encodeInspect = Schema.encodeEffect(Tools.inspect.successSchema);
const encodeAct = Schema.encodeEffect(Tools.act.successSchema);
const readChildren = Schema.decodeUnknownEffect(Schema.Struct({ children: Schema.Array(Schema.Unknown), _tag: Schema.optionalKey(Schema.Never), locator: Schema.optionalKey(Schema.Never) }));
const displayed = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ ref: Schema.Int, label: Schema.Unknown, value: Schema.Unknown, _tag: Schema.optionalKey(Schema.Never), locator: Schema.optionalKey(Schema.Never), positional: Schema.optionalKey(Schema.Never) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, frame, installation, instance, open, window } = SyntheticApplication;
const drawing = Effect.fnUntraced(function* (client: NonNullable<Parameters<typeof open>[0]>['client'] = {}) {
    const main = container(1, '["AXWindow","Canvas"]', { title: 'Canvas', window: window.number, children: [control(2, '["AXWindow","Canvas","AXButton"]', { text: 'Fill', positional: true, frame: window.frame })] });
    const application = yield* open({ read: (scope) => Effect.succeed(scope._tag === 'menus' ? { sequence: 0, elements: [] } : { sequence: 1, elements: [main] }), client });
    yield* application.run(Target.set({ row: installation, instance: instance.instance }));
    return application;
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
        const shown = yield* run(inspect(given)).pipe(Effect.flatMap(({ value }) => encodeInspect(value)));
        const elements = yield* shown.items === undefined ? readChildren(shown.tree?.elements?.[0]).pipe(Effect.flatMap(({ children }) => displayed(children))) : displayed(shown.items);
        assert.deepStrictEqual(
            elements.toSorted((left, right) => left.ref - right.ref),
            [
                { ref: 2, label: 'Fill', value: 'solid' },
                { ref: 3, label: { text: 'Fill Alpha', source: 'recognized' }, value: true },
            ],
        );
    }),
);

it.effect('hides the locator of the clipboard an act observes, its content kept', () =>
    Effect.gen(function* () {
        const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
        const { run } = yield* drawing({ act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'accepted' }))], state: instance.state, pasteboard: Result.succeed(pasteboard), released: [] }) });
        const { value } = yield* run(act(yield* decodeAct({ steps: [{ at: 2 }], observe: ['pasteboardText'] })));
        const shown = yield* encodeAct(value);
        assert.deepStrictEqual(shown.pasteboard, { types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
    }),
);

it.effect('leaves out launch facts and duplicate instances of an application already running, and elements of a view that opened no menu', () =>
    Effect.gen(function* () {
        const { run } = yield* drawing({ capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }) });
        const opened = yield* run(applications({ action: 'open', application: instance.instance }));
        const viewed = yield* run(view({ of: 2, frames: 6 }));
        const [application, image] = yield* Effect.all([encodeApplications(opened.value), encodeView(viewed.value)]);
        assert.deepStrictEqual([application.target, Object.hasOwn(application, 'launched'), Object.hasOwn(application, 'instances'), Object.hasOwn(image, 'captures'), Object.hasOwn(image, 'elements')], [instance.instance, false, false, true, false]);
    }),
);
