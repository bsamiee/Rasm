import { assert } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Photoshop } from '@rasm/photoshop/application';
import { PhotoshopTool } from '@rasm/photoshop/tool';
import { SearchError } from '@rasm/search/errors';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [FIXTURES] ------------------------------------------------------------------------

const ACTIVE_BRUSH = { key: 'paintbrushTool', title: 'Brush', classId: 'paintbrushTool' };
const BRUSH = new PhotoshopTool({ id: 'paintbrushTool', label: 'Brush', classId: 'paintbrushTool' });
const OPTIONS = { _obj: 'brushOptions', smoothing: true, opacity: 54, name: 'Architectural', size: { _unit: 'pixelsUnit', _value: 19 }, mode: { _enum: 'blendMode', _value: 'normal' }, advanced: { _obj: 'dynamics', scatter: { _unit: 'percentUnit', _value: 37 }, jitter: 4 }, unknown: { note: 'not an ActionObject' } };

const draw = (stroke: Parameters<PhotoshopTool['draw']>[0]) => Effect.flatMap(PhotoshopTool.active, (tool) => tool.draw(stroke));

const fakePathItems = ({ document }: FakePhotoshop['Service']) => {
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

FakePhotoshop.suite('PhotoshopTool', (it) => {
    // --- [OPTIONS]

    it.effect(
        'lists each option of the active tool it can write, nested ones under their path, and leaves out what it cannot write',
        Effect.fnUntraced(function* () {
            const { action, core } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValue(ACTIVE_BRUSH);
            action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            assert.sameDeepMembers(
                [...(yield* BRUSH.options())],
                [
                    { path: ['smoothing'], kind: 'toggle', value: true },
                    { path: ['opacity'], kind: 'number', value: 54 },
                    { path: ['name'], kind: 'text', value: 'Architectural' },
                    { path: ['size'], kind: 'measure', value: 19 },
                    { path: ['mode'], kind: 'choice', value: 'normal' },
                    { path: ['advanced', 'scatter'], kind: 'measure', value: 37 },
                    { path: ['advanced', 'jitter'], kind: 'number', value: 4 },
                ],
            );
        }),
    );

    it.effect(
        'refuses the options of a tool that is no longer active, which Photoshop states for the active tool alone',
        Effect.fnUntraced(function* () {
            const { action, core } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const failed = yield* Effect.flip(BRUSH.set(['opacity'], 12));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(failed.candidates, ['rect']);
            assert.isEmpty(core.executeAsModal.mock.calls);
        }),
    );

    it.effect.each([
        { path: ['size'], to: 26, written: { size: { _unit: 'pixelsUnit', _value: 26 } } },
        { path: ['mode'], to: 'multiply', written: { mode: { _enum: 'blendMode', _value: 'multiply' } } },
        { path: ['advanced', 'scatter'], to: 11, written: { advanced: { _obj: 'dynamics', scatter: { _unit: 'percentUnit', _value: 11 }, jitter: 4 } } },
    ] as const)(
        'sets $path in the unit or enumeration it holds, keeping its siblings',
        Effect.fnUntraced(function* ({ path, to, written }) {
            const { action, core } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValue(ACTIVE_BRUSH);
            action.batchPlay.mockResolvedValueOnce([{ currentToolOptions: OPTIONS }]).mockResolvedValueOnce([{}]);
            yield* BRUSH.set(path, to);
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
            core.getActiveTool.mockResolvedValue(ACTIVE_BRUSH);
            action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const failed = yield* Effect.flip(BRUSH.set(path, 12));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(failed.query, missing);
            assert.isEmpty(core.executeAsModal.mock.calls);
        }),
    );

    it.effect.each([
        { path: ['smoothing'], to: 'false' },
        { path: ['size'], to: '10' },
        { path: ['mode'], to: 1 },
        { path: ['unknown'], to: 'note' },
    ] as const)(
        'refuses $to for $path, a value the option cannot hold, without opening a modal scope',
        Effect.fnUntraced(function* ({ path, to }) {
            const { action, core } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValue(ACTIVE_BRUSH);
            action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const failed = yield* Effect.flip(BRUSH.set(path, to));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Invalid');
            assert.isEmpty(core.executeAsModal.mock.calls);
        }),
    );

    // --- [VIEWPORT]

    it.effect(
        'reads the viewport as its origin, its size from the far corner, and its affine transform',
        Effect.fnUntraced(function* () {
            const { action } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ viewInfo: { activeView: { globalBounds: { left: -17, top: 31, right: 289, bottom: 179 } } } }, { viewTransform: [2, 0.3, -0.4, 1.7, -31, 6] }]);
            assert.deepStrictEqual(
                yield* Photoshop.viewport,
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
        'reads no viewport, and asks Photoshop for none, without an active document',
        Effect.fnUntraced(function* () {
            const { app, action } = yield* FakePhotoshop;
            Object.assign(app, { activeDocument: null });
            assert.deepStrictEqual(yield* Photoshop.viewport, Option.none());
            assert.isEmpty(action.batchPlay.mock.calls);
        }),
    );

    // --- [DRAWING]

    it.effect.each([
        { modifiers: [], mode: 'set' },
        { modifiers: ['shift'], mode: 'addTo' },
        { modifiers: ['option'], mode: 'subtractFrom' },
        { modifiers: ['option', 'shift'], mode: 'intersectWith' },
    ] as const)(
        'selects the rectangle a reversed drag spans, holding $modifiers as $mode',
        Effect.fnUntraced(function* ({ modifiers, mode }) {
            const { document } = yield* FakePhotoshop;
            assert.deepStrictEqual(
                yield* draw({
                    points: [
                        [95, 83],
                        [19, 23],
                    ],
                    modifiers,
                }),
                { member: 'Selection.selectRectangle', approximated: ['feather of the tool', 'smoothing of the tool'] },
            );
            assert.deepStrictEqual(document.selection.selectRectangle.mock.calls, [[{ left: 19, top: 23, right: 95, bottom: 83 }, mode, undefined, undefined]]);
        }),
    );

    it.effect(
        'selects an ellipse through its own member and a lasso polygon through every point of the drag, with the edge a caller states',
        Effect.fnUntraced(function* () {
            const { core, document } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValueOnce({ classId: 'marqueeEllipTool', key: 'ellipse', title: 'Ellipse' }).mockResolvedValueOnce({ classId: 'lassoTool', key: 'lasso', title: 'Lasso' });
            const ellipse = yield* draw({
                points: [
                    [12, 17],
                    [75, 36],
                ],
                feather: 2.5,
                antiAlias: false,
            });
            const polygon = yield* draw({
                points: [
                    [91, 17],
                    [35, 61],
                    [24, 10],
                ],
                modifiers: ['shift'],
                feather: 0,
            });
            assert.deepStrictEqual(
                [ellipse, polygon],
                [
                    { member: 'Selection.selectEllipse', approximated: [] },
                    { member: 'Selection.selectPolygon', approximated: ['smoothing of the tool'] },
                ],
            );
            assert.deepStrictEqual(document.selection.selectEllipse.mock.calls, [[{ left: 12, top: 17, right: 75, bottom: 36 }, 'set', 2.5, false]]);
            assert.deepStrictEqual(document.selection.selectPolygon.mock.calls, [
                [
                    [
                        { x: 91, y: 17 },
                        { x: 35, y: 61 },
                        { x: 24, y: 10 },
                    ],
                    'addTo',
                    0,
                    undefined,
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
            yield* draw({
                points: [
                    [19, 23],
                    [95, 83],
                ],
            });
            assert.deepStrictEqual(document.selection[member].mock.calls, [[at, 'set']]);
        }),
    );

    it.effect(
        'moves each selected layer by the drag from its first to its last point, and reports the modifiers it drops',
        Effect.fnUntraced(function* () {
            const { app, core, document } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValue({ classId: 'moveTool', key: 'move', title: 'Move' });
            const first = new app.Layer(37, document);
            const second = new app.Layer(54, document);
            const unselected = new app.Layer(68, document);
            document.activeLayers = [first, second];
            const receipt = yield* draw({
                points: [
                    [37, 24],
                    [100, 8],
                    [12, 91],
                ],
                modifiers: ['shift'],
            });
            assert.deepStrictEqual([first.translate.mock.calls, second.translate.mock.calls, unselected.translate.mock.calls], [[[-25, 67]], [[-25, 67]], []]);
            assert.deepStrictEqual(receipt, { member: 'Layer.translate', approximated: ['modifiers'] });
        }),
    );

    it.effect.each([
        { pressure: 0.8, taper: true, approximated: ['pressure as a taper'] },
        { pressure: 0.25, taper: false, approximated: [] },
    ])(
        'strokes a painting tool along a temporary path through every point, with taper=$taper when pressure varies, then removes the path',
        Effect.fnUntraced(function* ({ pressure, taper, approximated }) {
            const photoshop = yield* FakePhotoshop;
            photoshop.core.getActiveTool.mockResolvedValue({ classId: 'paintbrushTool', key: 'brush', title: 'Brush' });
            const { add, strokePath, original } = fakePathItems(photoshop);
            const receipt = yield* draw({
                points: [
                    [17, 23, 0.25],
                    [83, 19, 0.25],
                    [99, 71, pressure],
                ],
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
            assert.deepStrictEqual(strokePath.mock.calls, [['paintbrushTool', taper]]);
            assert.deepStrictEqual([...photoshop.document.pathItems], [original]);
            assert.deepStrictEqual(receipt, { member: 'PathItem.strokePath paintbrushTool', approximated });
        }),
    );

    it.effect(
        'removes the temporary path when Photoshop refuses to stroke it',
        Effect.fnUntraced(function* () {
            const photoshop = yield* FakePhotoshop;
            photoshop.core.getActiveTool.mockResolvedValue({ classId: 'paintbrushTool', key: 'brush', title: 'Brush' });
            const { strokePath, original } = fakePathItems(photoshop);
            const cause = new Error('stroke refused');
            strokePath.mockRejectedValue(cause);
            const failed = yield* Effect.flip(
                draw({
                    points: [
                        [17, 23],
                        [99, 71],
                    ],
                }),
            );
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause, [...photoshop.document.pathItems]], ['Refused', cause, [original]]);
        }),
    );

    it.effect(
        'refuses to draw with a tool Photoshop exposes no member for, naming it, without opening a modal scope',
        Effect.fnUntraced(function* () {
            const { core } = yield* FakePhotoshop;
            core.getActiveTool.mockResolvedValue({ classId: 'unsupportedTool', key: 'unsupported', title: 'Unsupported' });
            const failed = yield* Effect.flip(draw({ points: [[17, 19]] }));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(failed.query, 'unsupportedTool');
            assert.isEmpty(core.executeAsModal.mock.calls);
        }),
    );
});
