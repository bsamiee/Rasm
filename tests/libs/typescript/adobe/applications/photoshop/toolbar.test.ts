import { assert } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { toolbar } from '@rasm/photoshop/toolbar';
import { SearchError } from '@rasm/search/errors';
import { constants } from 'adobe:photoshop';
import { Duration, Effect, Option } from 'effect';
import { vi } from 'vitest';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [FIXTURES] ------------------------------------------------------------------------

const OPTIONS = { _obj: 'brushOptions', smoothing: true, opacity: 54, name: 'Architectural', size: { _unit: 'pixelsUnit', _value: 19 }, mode: { _enum: 'blendMode', _value: 'normal' }, advanced: { _obj: 'dynamics', scatter: { _unit: 'percentUnit', _value: 37 }, jitter: 4 }, unknown: { note: 'not an ActionObject' } };

const holdPaths = ({ document }: FakePhotoshop['Service']) => {
    const strokePath = vi.fn<(tool: string, pressure: boolean) => Promise<void>>(() => Promise.resolve());
    const original = { name: 'paintbrushTool 0' };
    const paths = new Map([[original.name, original]]);
    const add = vi.fn<(name: string, subpaths: readonly [{ readonly entireSubPath: readonly { readonly anchor: unknown }[] }]) => void>((name) => {
        const item = { name, strokePath, remove: () => Promise.resolve(paths.delete(name)) };
        paths.set(name, item);
    });
    Object.defineProperty(document, 'pathItems', { get: () => Object.assign([...paths.values()], { add, getByName: (name: string) => paths.get(name) }) });
    return { add, strokePath, original };
};

// --- [TESTS] ---------------------------------------------------------------------------

FakePhotoshop.suite('toolbar', (it) => {
    it.effect(
        'describes each writable option of the current tool under its full locator, nested options included, and leaves out what it cannot write',
        Effect.fnUntraced(function* () {
            const { action } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const at = ['toolbar', 'tool'] as const;
            assert.sameDeepMembers(
                [...(yield* toolbar.options.describe([at]))],
                [
                    { kind: 'toggle', value: { _tag: 'bool', value: true }, label: { text: 'smoothing' }, locator: [at, ['brushOptions', 'smoothing']] },
                    { kind: 'number', value: { _tag: 'real', value: 54 }, label: { text: 'opacity' }, locator: [at, ['brushOptions', 'opacity']] },
                    { kind: 'text', value: { _tag: 'text', value: 'Architectural' }, label: { text: 'name' }, locator: [at, ['brushOptions', 'name']] },
                    { kind: 'measure', value: { _tag: 'real', value: 19 }, label: { text: 'size' }, locator: [at, ['brushOptions', 'size']] },
                    { kind: 'choice', selected: 'attribute', value: { _tag: 'text', value: 'normal' }, label: { text: 'mode' }, locator: [at, ['brushOptions', 'mode']] },
                    { kind: 'measure', value: { _tag: 'real', value: 37 }, label: { text: 'scatter' }, locator: [at, ['brushOptions', 'advanced'], ['dynamics', 'scatter']] },
                    { kind: 'number', value: { _tag: 'real', value: 4 }, label: { text: 'jitter' }, locator: [at, ['brushOptions', 'advanced'], ['dynamics', 'jitter']] },
                ],
            );
        }),
    );

    it.effect.each([
        { path: ['size'], to: 26, written: { size: { _unit: 'pixelsUnit', _value: 26 } } },
        { path: ['mode'], to: 'multiply', written: { mode: { _enum: 'blendMode', _value: 'multiply' } } },
        { path: ['advanced', 'scatter'], to: 11, written: { advanced: { _obj: 'dynamics', scatter: { _unit: 'percentUnit', _value: 11 }, jitter: 4 } } },
    ] as const)(
        'sets $path in the unit or enumeration it holds, keeping its siblings',
        Effect.fnUntraced(function* ({ path, to, written }) {
            const { action } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValueOnce([{ currentToolOptions: OPTIONS }]).mockResolvedValueOnce([{}]);
            yield* toolbar.options.operate('paintbrushTool', path, to);
            assert.deepStrictEqual(action.batchPlay.mock.lastCall, [[{ _obj: 'set', _target: [{ _ref: 'paintbrushTool' }], to: { _obj: 'brushOptions', ...written } }], {}]);
        }),
    );

    it.effect.each([
        { path: ['advanced', 'missing'], owner: 'dynamics', missing: 'missing' },
        { path: ['opacity', 'value'], owner: 'brushOptions', missing: 'opacity' },
    ] as const)(
        'refuses $path, which names no option of $owner, without setting anything',
        Effect.fnUntraced(function* ({ path, missing }) {
            const { action, core } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const failed = yield* Effect.flip(toolbar.options.operate('paintbrushTool', path, 12));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(failed.query, Option.some(missing));
            assert.isEmpty(core.executeAsModal.mock.calls);
        }),
    );

    it.effect.each([
        { path: ['smoothing'], to: 'false' },
        { path: ['size'], to: '10' },
        { path: ['mode'], to: 1 },
        { path: ['unknown'], to: {} },
    ] as const)(
        'refuses $to for $path, a value the option cannot hold, without opening a modal scope',
        Effect.fnUntraced(function* ({ path, to }) {
            const { action, core } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const failed = yield* Effect.flip(toolbar.options.operate('paintbrushTool', path, to));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Invalid');
            assert.isEmpty(core.executeAsModal.mock.calls);
        }),
    );

    it.effect(
        'reads the canvas view as its origin, its size from the far corner, and its affine transform',
        Effect.fnUntraced(function* () {
            const { action } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ viewInfo: { activeView: { globalBounds: { left: -17, top: 31, right: 289, bottom: 179 } } } }, { viewTransform: [2, 0.3, -0.4, 1.7, -31, 6] }]);
            assert.deepStrictEqual(
                yield* toolbar.canvas.view,
                Option.some({
                    frame: [
                        [-17, 31],
                        [306, 148],
                    ],
                    transform: [2, 0.3, -0.4, 1.7, -31, 6],
                }),
            );
        }),
    );

    it.effect(
        'reads no canvas view, and asks Photoshop for none, without an active document',
        Effect.fnUntraced(function* () {
            const { app, action } = yield* FakePhotoshop;
            Object.assign(app, { activeDocument: null });
            assert.deepStrictEqual(yield* toolbar.canvas.view, Option.none());
            assert.isEmpty(action.batchPlay.mock.calls);
        }),
    );

    it.effect.each([
        { modifiers: [], mode: constants.SelectionType.REPLACE },
        { modifiers: ['shift'], mode: constants.SelectionType.EXTEND },
        { modifiers: ['option'], mode: constants.SelectionType.DIMINISH },
        { modifiers: ['option', 'shift'], mode: constants.SelectionType.INTERSECT },
    ] as const)(
        'selects the rectangle a reversed drag spans, holding $modifiers as $mode',
        Effect.fnUntraced(function* ({ modifiers, mode }) {
            const { document } = yield* FakePhotoshop;
            assert.deepStrictEqual(yield* toolbar.canvas.apply({ pointer: [95, 83], path: [[19, 23]], modifiers }), { member: 'Selection.selectRectangle', approximated: [] });
            assert.deepStrictEqual(document.selection.selectRectangle.mock.calls, [[{ left: 19, top: 23, right: 95, bottom: 83 }, mode]]);
        }),
    );

    it.effect(
        'selects an ellipse through its own member, and a lasso polygon through every point of the drag',
        Effect.fnUntraced(function* () {
            const { core, document } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValueOnce({ classId: 'marqueeEllipTool', key: 'ellipse', title: 'Ellipse' }).mockResolvedValueOnce({ classId: 'lassoTool', key: 'lasso', title: 'Lasso' });
            const ellipse = yield* toolbar.canvas.apply({ pointer: [12, 17], path: [[75, 36]], modifiers: [] });
            const polygon = yield* toolbar.canvas.apply({
                pointer: [91, 17],
                path: [
                    [35, 61],
                    [24, 10],
                ],
                modifiers: ['shift'],
            });
            assert.deepStrictEqual([ellipse.member, polygon.member], ['Selection.selectEllipse', 'Selection.selectPolygon']);
            assert.deepStrictEqual(document.selection.selectEllipse.mock.calls, [[{ left: 12, top: 17, right: 75, bottom: 36 }, constants.SelectionType.REPLACE]]);
            assert.deepStrictEqual(document.selection.selectPolygon.mock.calls, [
                [
                    [
                        { x: 91, y: 17 },
                        { x: 35, y: 61 },
                        { x: 24, y: 10 },
                    ],
                    constants.SelectionType.EXTEND,
                ],
            ]);
            assert.isEmpty(document.selection.selectRectangle.mock.calls);
        }),
    );

    it.effect.each([
        { classId: 'marqueeSingleRowTool', member: 'selectRow', at: 83 },
        { classId: 'marqueeSingleColumnTool', member: 'selectColumn', at: 95 },
    ] as const)(
        'selects through $member at the point the drag ends on',
        Effect.fnUntraced(function* ({ classId, member, at }) {
            const { core, document } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValue({ classId, key: 'single', title: 'Single' });
            yield* toolbar.canvas.apply({ pointer: [19, 23], path: [[95, 83]], modifiers: [] });
            assert.deepStrictEqual(document.selection[member].mock.calls, [[at, constants.SelectionType.REPLACE]]);
        }),
    );

    it.effect(
        'moves each selected layer by the drag from its first to its last point, and reports the timing and modifiers it drops',
        Effect.fnUntraced(function* () {
            const { app, core, document } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValue({ classId: 'moveTool', key: 'move', title: 'Move' });
            const first = new app.Layer(37, document);
            const second = new app.Layer(54, document);
            const unselected = new app.Layer(68, document);
            document.layers = [first, second, unselected];
            document.activeLayers = [first, second];
            const receipt = yield* toolbar.canvas.apply({
                pointer: [37, 24],
                path: [
                    [100, 8],
                    [12, 91],
                ],
                modifiers: ['shift'],
                hold: Duration.millis(33),
            });
            assert.deepStrictEqual([first.translate.mock.calls, second.translate.mock.calls, unselected.translate.mock.calls], [[[-25, 67]], [[-25, 67]], []]);
            assert.deepStrictEqual(receipt, { member: 'Layer.translate', approximated: ['timing', 'modifiers'] });
        }),
    );

    it.effect.each([
        { pressure: 0.8, taper: true, approximated: ['pressure as a taper', 'tilt', 'modifiers'] },
        { pressure: 0.25, taper: false, approximated: ['tilt', 'modifiers'] },
    ])(
        'strokes a painting tool along a temporary path through every point, with taper=$taper when pressure varies, then removes the path',
        Effect.fnUntraced(function* ({ pressure, taper, approximated }) {
            const photoshop = yield* FakePhotoshop;
            photoshop.core.getActiveTool.mockResolvedValue({ classId: constants.ToolType.BRUSH, key: 'brush', title: 'Brush' });
            const { add, strokePath, original } = holdPaths(photoshop);
            const receipt = yield* toolbar.canvas.apply({
                pointer: [17, 23, 0.25, 0.1, 0.4],
                path: [
                    [83, 19, 0.25],
                    [99, 71, pressure, -0.2, 0.4],
                ],
                modifiers: ['command'],
            });
            assert.deepStrictEqual(
                add.mock.calls.map(([name, [{ entireSubPath }]]) => [name, entireSubPath.map(({ anchor }) => anchor)]),
                [
                    [
                        'paintbrushTool 1',
                        [
                            [17, 23],
                            [83, 19],
                            [99, 71],
                        ],
                    ],
                ],
            );
            assert.deepStrictEqual(strokePath.mock.calls, [[constants.ToolType.BRUSH, taper]]);
            assert.deepStrictEqual([...photoshop.document.pathItems], [original]);
            assert.deepStrictEqual(receipt, { member: 'PathItem.strokePath paintbrushTool', approximated });
        }),
    );

    it.effect(
        'removes the temporary path when Photoshop refuses to stroke it',
        Effect.fnUntraced(function* () {
            const photoshop = yield* FakePhotoshop;
            photoshop.core.getActiveTool.mockResolvedValue({ classId: constants.ToolType.BRUSH, key: 'brush', title: 'Brush' });
            const { strokePath, original } = holdPaths(photoshop);
            const cause = new Error('stroke refused');
            strokePath.mockRejectedValue(cause);
            const failed = yield* Effect.flip(toolbar.canvas.apply({ pointer: [17, 23], path: [[99, 71]], modifiers: [] }));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause, [...photoshop.document.pathItems]], ['Refused', cause, [original]]);
        }),
    );

    it.effect(
        'refuses to draw with a tool Photoshop exposes no member for, naming it, without opening a modal scope',
        Effect.fnUntraced(function* () {
            const { core } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValue({ classId: 'unsupportedTool', key: 'unsupported', title: 'Unsupported' });
            const failed = yield* Effect.flip(toolbar.canvas.apply({ pointer: [17, 19], modifiers: [] }));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(failed.query, Option.some('unsupportedTool'));
            assert.isEmpty(core.executeAsModal.mock.calls);
        }),
    );
});
