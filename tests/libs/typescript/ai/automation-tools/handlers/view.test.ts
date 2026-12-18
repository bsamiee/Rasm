import { assert, it } from '@effect/vitest';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { View } from '@rasm/automation-tools/handlers/view';
import { Target } from '@rasm/automation-tools/target';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { Effect, Number, Ref, Result } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, fixture, live, row, tree, window } = Fixtures;

const frame = Capture.Frame.make({ png: Uint8Array.of(137, 80, 78, 71), width: 120, height: 80, frame: window.frame, windows: [window.number], backingStore: true });
const source = Capture.fields.source.cases.windows.make({ numbers: [window.number] });
const sendFrame = View.emitFrames({ instance: live.instance, state: live.state, before: live.state }, source, [frame]);
const target = { row, live };

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('converts asymmetric image pixels into window coordinates and refuses the exclusive right and bottom edge', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture();
        yield* run(sendFrame);
        const { value } = yield* run(View.point(target, { state: live.state, within: undefined }));
        assert.deepStrictEqual(value([25, 60]), Result.succeed({ at: [150, 320], windows: [7] }));
        const beyond = yield* Effect.forEach(
            [
                [120, 0],
                [0, 80],
                [-1, 10],
            ] as const,
            (pixel) => value(pixel).pipe(Effect.fromResult, Effect.flip),
        );
        assert.deepStrictEqual(
            beyond.map(({ _tag }) => _tag),
            ['InvalidParams', 'InvalidParams', 'InvalidParams'],
        );
        assert.deepStrictEqual(
            beyond.map(({ message }) => message),
            ['point 120,0 outside image of 120 by 80 pixels', 'point 0,80 outside image of 120 by 80 pixels', 'point -1,10 outside image of 120 by 80 pixels'],
        );
    }),
);

it.effect('returns StaleImage if a captured window has moved since the image was shown', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture();
        yield* run(sendFrame);
        const moved = { ...window, frame: [[101, 200], window.frame[1]] } as const;
        const state = Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows: [moved] });
        const { value } = yield* run(View.point(target, { state, within: undefined }));
        const error = yield* value([25, 60]).pipe(Effect.fromResult, Effect.flip);
        assert.deepStrictEqual('reason' in error ? error.reason : undefined, { _tag: 'StaleImage', windows: [7] });
    }),
);

it.effect.each([
    { count: 2, opaque: false, asked: false },
    { count: 3, opaque: false, asked: true },
])('reads visible text only when asked ($count controls, opaque=$opaque, asked=$asked)', ({ count, opaque, asked }) =>
    Effect.gen(function* () {
        const captures = yield* Ref.make<readonly Capture['mode'][]>([]);
        const controls = Array.from({ length: count }, (_, index) => control(2 + index, `brush-${index}`, { text: `Brush ${index}` }));
        const { run } = yield* fixture({
            read: (scope) => Effect.succeed(tree(11, scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: controls, opaque, window: 7 })] : [])),
            client: { capture: ({ mode }) => Ref.update(captures, (held) => [...held, mode]).pipe(Effect.as({ frames: [Result.succeed(frame)] })) },
        });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read(target));
        const { value } = yield* run(View.run({ frames: 6, ...(asked && { text: true }) }));
        assert.deepStrictEqual(yield* Ref.get(captures), [{ _tag: 'still', annotations: [], text: asked }]);
        assert.deepStrictEqual(
            value.captures.map(({ instance, frames }) => [instance, frames.map(Result.map(({ width, height }) => [width, height]))]),
            [[live.instance, [Result.succeed([120, 80])]]],
        );
    }),
);

it.effect('views a window number or cached container without triggering a full interface read', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make(0);
        const main = container(1, 'main', { title: 'Canvas', window: window.number, children: [] });
        const { run } = yield* fixture({ read: (scope) => Ref.update(reads, Number.increment).pipe(Effect.as(tree(1, scope._tag === 'application' ? [main] : []))), client: { capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }) } });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(View.run({ of: window.number, frames: 6 }));
        assert.strictEqual(yield* Ref.get(reads), 0);
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, 0);
        yield* run(View.run({ of: 1, frames: 6 }));
        assert.strictEqual(yield* Ref.get(reads), 0);
    }),
);
