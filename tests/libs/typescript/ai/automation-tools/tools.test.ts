import { assert, it } from '@effect/vitest';
import { Act } from '@rasm/automation-tools/handlers/act';
import { Applications } from '@rasm/automation-tools/handlers/applications';
import { Inspect } from '@rasm/automation-tools/handlers/inspect';
import { View } from '@rasm/automation-tools/handlers/view';
import { Tools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { Capture } from '@rasm/macos-automation/capture';
import { Duration, Effect, Result, Schema } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, fixture, tree, window } = Fixtures;

const frame = Capture.Frame.make({ png: Uint8Array.of(137, 80, 78, 71), width: 120, height: 80, frame: window.frame, windows: [window.number], backingStore: true });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeView = Schema.decodeUnknownEffect(Tools.viewWithObject.parametersSchema);
const decodeAct = Schema.decodeUnknownEffect(Tools.act.parametersSchema);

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

it.effect.each([
    [0, 0, 0, 12],
    [0, 0, 11, 0],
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

it.effect('strips internal locator and positional fields across inspect, view, applications, and act pasteboard outputs', () =>
    Effect.gen(function* () {
        const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
        const main = container(1, '["AXWindow","Canvas"]', { title: 'Canvas', window: window.number, children: [control(2, '["AXWindow","Canvas","AXButton"]', { text: 'Fill', positional: true, frame: window.frame })] });
        const { run } = yield* fixture({
            read: (scope) => Effect.succeed(scope._tag === 'menus' ? tree(0, []) : tree(1, [main])),
            client: { capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }), act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'accepted' }))], state: Fixtures.live.state, pasteboard: Result.succeed(pasteboard), released: [] }) },
        });
        const opened = yield* run(Applications.run({ action: 'open', application: Fixtures.live.instance }));
        const inspected = yield* run(Inspect.run({}));
        const searched = yield* run(Inspect.run({ find: 'Fill' }));
        const viewed = yield* run(View.run({ of: 2, frames: 6 }));
        const acted = yield* run(Act.run(yield* decodeAct({ steps: [{ at: 2 }], observe: ['pasteboardText'] })));
        const encoded = yield* Effect.all([
            Schema.encodeEffect(Schema.fromJsonString(Tools.applications.successSchema))(opened.value),
            Schema.encodeEffect(Schema.fromJsonString(Tools.inspect.successSchema))(inspected.value),
            Schema.encodeEffect(Schema.fromJsonString(Tools.inspect.successSchema))(searched.value),
            Schema.encodeEffect(Schema.fromJsonString(Tools.view.successSchema))(viewed.value),
            Schema.encodeEffect(Schema.fromJsonString(Tools.act.successSchema))(acted.value),
        ]);
        assert.deepStrictEqual(
            encoded.map((serialized) => [serialized.includes('"locator"'), serialized.includes('"positional"')]),
            encoded.map(() => [false, false]),
        );
        assert.deepStrictEqual([encoded[0].includes('"launched"'), encoded[3].includes('"elements"')], [false, false]);
    }),
);
