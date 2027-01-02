import { assert } from '@effect/vitest';
import { PhotoshopInterface } from '@rasm/photoshop/interface';
import { Duration, Effect } from 'effect';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [TESTS] ---------------------------------------------------------------------------

FakePhotoshop.suite('PhotoshopInterface', (it) => {
    it.effect(
        'describes the options of the active tool as controls under it, and sets one by the locator it was given',
        Effect.fnUntraced(function* () {
            const { app, action } = yield* FakePhotoshop;
            Object.assign(app, { activeDocument: null });
            action.batchPlay.mockResolvedValue([{ currentToolOptions: { _obj: 'brushOptions', opacity: 54, advanced: { _obj: 'dynamics', mode: { _enum: 'blendMode', _value: 'normal' } } } }]);
            const { containers } = yield* PhotoshopInterface.describe({});
            const [, opacity, mode] = containers[0]?.controls ?? [];
            assert.deepInclude(opacity, { kind: 'number', label: { text: 'opacity' }, value: { _tag: 'real', value: 54 } });
            assert.deepInclude(mode, { kind: 'choice', label: { text: 'mode' }, value: { _tag: 'text', value: 'normal' }, selected: 'attribute' });
            assert(mode !== undefined);
            yield* PhotoshopInterface.operate({ _tag: 'press', locator: mode.locator, to: 'multiply' });
            assert.deepStrictEqual(action.batchPlay.mock.lastCall?.[0], [{ _obj: 'set', _target: [{ _ref: 'rect' }], to: { _obj: 'brushOptions', advanced: { _obj: 'dynamics', mode: { _enum: 'blendMode', _value: 'multiply' } } } }]);
        }),
    );

    it.effect(
        'draws a screen gesture in document pixels, and reports the tilt, timing and modifiers a stroke cannot carry',
        Effect.fnUntraced(function* () {
            const { action, document } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ viewInfo: { activeView: { globalBounds: { left: 100, top: 200, right: 300, bottom: 400 } } } }, { viewTransform: [2, 0, 0, 2, -5, 5] }]);
            const receipt = yield* PhotoshopInterface.operate({
                _tag: 'pointer',
                locator: [
                    ['toolbar', 'tool'],
                    ['region', 'canvas'],
                ],
                input: { pointer: { at: [110, 210], pressure: 0.5, tilt: [0.1, 0.4] }, path: [{ at: [120, 230], pressure: 0.5, rotation: 0 }], stylus: { pointingDevice: 'pen' }, modifiers: ['shift', 'command'], hold: Duration.millis(33) },
            });
            assert.deepStrictEqual(document.selection.selectRectangle.mock.calls, [[{ left: 15, top: 25, right: 35, bottom: 65 }, 'addTo', undefined, undefined]]);
            assert.deepInclude(receipt, { member: 'Selection.selectRectangle', approximated: ['feather of the tool', 'smoothing of the tool', 'tilt', 'rotation', 'stylus', 'timing', 'modifiers'] });
        }),
    );
});
