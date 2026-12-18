import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { View } from '@rasm/automation-tools/handlers/view';
import { Target } from '@rasm/automation-tools/target';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Array, Duration, Effect, Number, Ref, Result, Struct, SubscriptionRef } from 'effect';
import { McpSchema } from 'effect/ai';
import { SyntheticApplication } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, frame, installation, instance, open, target, window } = SyntheticApplication;
const source = Capture.fields.source.cases.windows.make({ numbers: [window.number] });
const panel = { ...window, number: 5, kind: 'panel' as const };
const prompt = { ...window, number: 9, prompting: true, kind: 'dialog' as const };
const sendFrame = View.emitFrames({ instance: instance.instance, state: instance.state, before: instance.state }, source, [frame]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const shows = (...windows: readonly (typeof window)[]) => Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows });
const showing = (...windows: readonly (typeof window)[]) => Instance.Watched.make(Struct.assign(instance, { state: shows(...windows) }));
const capturing = Effect.fnUntraced(function* (client: NonNullable<Parameters<typeof open>[0]>['client'] = {}) {
    const sources = yield* Ref.make<readonly Capture['source'][]>([]);
    return { ...(yield* open({ client: { capture: ({ source: asked }) => Ref.update(sources, Array.append(asked)).pipe(Effect.as({ frames: [Result.succeed(frame)] })), ...client } })), sources };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('places a pixel of a shown window on the screen, its far corner only where the caller includes edges', () =>
    Effect.gen(function* () {
        const { run } = yield* open();
        yield* run(sendFrame);
        const { value } = yield* run(View.point(target, { state: instance.state, within: undefined }));
        assert.deepStrictEqual(value([25, 60]), Result.succeed({ at: [150, 320], windows: [7] }));
        assert.deepStrictEqual(value([120, 80], Number.isLessThanOrEqualTo), Result.succeed({ at: [340, 360], windows: [7] }));
        const beyond = yield* Effect.forEach([[120, 0] as const, [0, 80] as const, [-1, 10] as const], (pixel) => value(pixel).pipe(Effect.fromResult, Effect.flip));
        assert.deepStrictEqual(
            beyond.map(({ _tag, message }) => [_tag, message]),
            [
                ['InvalidParams', 'point 120,0 outside image of 120 by 80 pixels'],
                ['InvalidParams', 'point 0,80 outside image of 120 by 80 pixels'],
                ['InvalidParams', 'point -1,10 outside image of 120 by 80 pixels'],
            ],
        );
    }),
);

it.effect('asks which of several shown windows a pixel counts in, and takes the one named', () =>
    Effect.gen(function* () {
        const second = { ...window, number: 8, container: 2 };
        const state = shows(window, second);
        const { run } = yield* open();
        yield* Effect.forEach([window, second], ({ number, frame: placed }) => run(View.emitFrames({ instance: instance.instance, state, before: state }, Capture.fields.source.cases.windows.make({ numbers: [number] }), [Capture.Frame.make({ ...frame, frame: placed, windows: [number] })])));
        const unnamed = yield* run(View.point(target, { state, within: undefined }));
        const refused = yield* unnamed.value([25, 60]).pipe(Effect.fromResult, Effect.flip);
        assertInstanceOf(refused, McpSchema.InvalidParams);
        assert.include(refused.message, 'in required among images of windows 7 and 8');
        const named = yield* run(View.point(target, { state, within: 8 }));
        assert.deepStrictEqual(named.value([25, 60]), Result.succeed({ at: [150, 320], windows: [8] }));
    }),
);

it.effect('refuses a pixel of a window moved since its image was shown', () =>
    Effect.gen(function* () {
        const { run } = yield* open();
        yield* run(sendFrame);
        const moved = { ...window, frame: [[101, 200], window.frame[1]] } as const;
        const state = shows(moved);
        const { value } = yield* run(View.point(target, { state, within: undefined }));
        const error = yield* value([25, 60]).pipe(Effect.fromResult, Effect.flip);
        assertInstanceOf(error, AutomationToolsError);
        assert.deepStrictEqual(error.reason, { _tag: 'StaleImage', windows: [7] });
    }),
);

it.effect.each([
    { annotations: false, text: false },
    { annotations: false, text: true },
    { annotations: true, text: false },
])('passes annotations and text capture flags only when requested (annotations=$annotations, text=$text)', ({ annotations, text }) =>
    Effect.gen(function* () {
        const captures = yield* Ref.make<readonly Capture['mode'][]>([]);
        const brush = control(2, 'brush', {
            text: 'Brush',
            frame: [
                [110, 210],
                [40, 20],
            ],
        });
        const { run } = yield* open({
            read: (scope) => Effect.succeed({ sequence: 11, elements: scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: [brush], window: 7 })] : [] }),
            client: { capture: ({ mode }) => Ref.update(captures, (held) => [...held, mode]).pipe(Effect.as({ frames: [Result.succeed(frame)] })) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(InterfaceIndex.read(target));
        const { value } = yield* run(View.run({ frames: 6, annotations, text }));
        assert.deepStrictEqual(yield* Ref.get(captures), [
            {
                _tag: 'still',
                annotations: annotations
                    ? [
                          {
                              frame: [
                                  [110, 210],
                                  [40, 20],
                              ],
                              label: '2',
                          },
                      ]
                    : [],
                text,
            },
        ]);
        assert.deepStrictEqual(
            value.captures.map(({ instance: id, frames }) => [id, frames.map(Result.map(({ width, height }) => [width, height]))]),
            [[instance.instance, [Result.succeed([120, 80])]]],
        );
    }),
);

it.effect('views a window number or cached container without triggering a full interface read', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make(0);
        const main = container(1, 'main', { title: 'Canvas', window: window.number, children: [] });
        const { run } = yield* open({ read: (scope) => Ref.update(reads, Number.increment).pipe(Effect.as({ sequence: 1, elements: scope._tag === 'application' ? [main] : [] })), client: { capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }) } });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(View.run({ of: window.number, frames: 6 }));
        assert.strictEqual(yield* Ref.get(reads), 0);
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, 0);
        yield* run(View.run({ of: 1, frames: 6 }));
        assert.strictEqual(yield* Ref.get(reads), 0);
    }),
);

it.effect.each([{ duration: Duration.millis(200) }, { text: true }])('refuses %j of the whole screen, which no target is held for', (given) =>
    Effect.gen(function* () {
        const { run } = yield* open();
        const { value } = yield* run(Effect.flip(View.run({ of: 'all', frames: 6, ...given })));
        assertInstanceOf(value, McpSchema.InvalidParams);
        assert.include(value.message, 'without a target takes no duration or text');
    }),
);

it.effect('shows the whole screen for all without a target, and only the presented windows of a target held', () =>
    Effect.gen(function* () {
        const { run, running, sources } = yield* capturing({ screen: () => Effect.succeed({ frames: [Result.succeed(frame)] }) });
        const { value } = yield* run(View.run({ of: 'all', frames: 6 }));
        assert.deepStrictEqual([value.captures.map(({ instance: owner }) => owner), yield* Ref.get(sources)], [[undefined], []]);
        yield* SubscriptionRef.set(running, [showing(window, { ...window, number: 8, presented: false }, { ...window, number: 9 })]);
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(View.run({ of: 'all', frames: 6 }));
        assert.deepStrictEqual(yield* Ref.get(sources), [{ _tag: 'windows', numbers: [7, 9] }]);
    }),
);

it.effect.each([
    { case: 'a prompt above the window', stack: [panel, prompt, window], numbers: [9, 12] },
    { case: 'a window above the prompt', stack: [panel, window, prompt], numbers: [7, 12] },
    { case: 'panels alone', stack: [panel], numbers: [5, 12] },
] as const)('shows as front the frontmost window or prompt past the panels above it, with the open menus, for $case', ({ stack, numbers }) =>
    Effect.gen(function* () {
        const { run, running, sources } = yield* capturing();
        yield* SubscriptionRef.set(running, [showing(...stack, { ...window, number: 12, kind: 'menu' })]);
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(View.run({ of: 'front', frames: 6 }));
        assert.deepStrictEqual(yield* Ref.get(sources), [{ _tag: 'windows', numbers }]);
    }),
);

it.effect('refuses front of a target that presents no window, naming the state of each', () =>
    Effect.gen(function* () {
        const { run, running } = yield* open();
        yield* SubscriptionRef.set(running, [showing({ ...window, presented: false, minimized: true }, { ...window, number: 8, presented: false })]);
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Effect.flip(View.run({ of: 'front', frames: 6 })));
        assertInstanceOf(value, AutomationError);
        assert.strictEqual(value.reason._tag, 'NotOpen');
        assert.deepStrictEqual(value.values, ['window 7 minimized', 'window 8 not presented']);
    }),
);

it.effect('shows the windows of a document in whatever application has it open, and refuses a document none has', () =>
    Effect.gen(function* () {
        const { run, running, sources } = yield* capturing();
        yield* SubscriptionRef.set(running, [showing({ ...window, document: 'file:///synthetic/board.sketch' }, { ...window, number: 8, document: 'file:///synthetic/other.sketch' })]);
        yield* run(View.run({ of: 'document', id: 'file:///synthetic/board.sketch', frames: 6 }));
        assert.deepStrictEqual(yield* Ref.get(sources), [{ _tag: 'windows', numbers: [7] }]);
        const { value } = yield* run(Effect.flip(View.run({ of: 'document', id: 'file:///synthetic/none.sketch', frames: 6 })));
        assertInstanceOf(value, AutomationError);
        assert.strictEqual(value.reason._tag, 'NotOpen');
    }),
);

it.effect('refuses an object where no renderer draws it', () =>
    Effect.gen(function* () {
        const { run } = yield* open();
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Effect.flip(View.run({ of: 'object', id: 'layer-1', frames: 6 })));
        assertInstanceOf(value, AutomationToolsError);
        assert.deepStrictEqual(value.reason, { _tag: 'Unsupported', capability: 'renderer' });
    }),
);

it.effect('captures a rectangle of the last image at its place on the screen', () =>
    Effect.gen(function* () {
        const { run, sources } = yield* capturing();
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(sendFrame);
        yield* run(View.run({ of: [60, 40, 60, 40], frames: 6 }));
        assert.deepStrictEqual(yield* Ref.get(sources), [
            {
                _tag: 'region',
                window: window.number,
                frame: [
                    [220, 280],
                    [120, 80],
                ],
            },
        ]);
    }),
);
