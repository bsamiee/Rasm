import { assert, describe, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { render } from '@rasm/photoshop/render';
import { Photoshop } from '@rasm/photoshop/scripting/application';
import { toolbar } from '@rasm/photoshop/workspace/toolbar';
import { SearchError } from '@rasm/search/errors';
import { Duration, Effect, Option } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/host';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = {
    _obj: 'brushOptions',
    smoothing: true,
    opacity: 54,
    name: 'Architectural',
    size: { _unit: 'pixelsUnit', _value: 19 },
    mode: { _enum: 'blendMode', _value: 'normal' },
    advanced: { _obj: 'dynamics', scatter: { _unit: 'percentUnit', _value: 37 }, jitter: 4 },
    unknown: { note: 'not an ActionObject' },
};
const unsupported = (): never => {
    throw new Error('the image export owns file operations');
};
const FILE: Parameters<typeof render>[1] = {
    isEntry: true,
    isFile: true,
    isFolder: false,
    name: 'proof.png',
    nativePath: '/plugin/temp/proof.png',
    url: 'file:///plugin/temp/proof.png',
    get provider() {
        return unsupported();
    },
    get mode() {
        return unsupported();
    },
    copyTo: unsupported,
    moveTo: unsupported,
    delete: unsupported,
    getMetadata: unsupported,
    read: unsupported,
    write: unsupported,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const tree = (doc: InstanceType<typeof Host.Document>) => {
    const group = new Host.Layer(12, doc);
    const inner = new Host.Layer(27, doc, group);
    const target = new Host.Layer(63, doc, inner);
    Object.assign(target, { bounds: { left: 13, top: 21, right: 89, bottom: 134 } });
    const sibling = new Host.Layer(71, doc, inner);
    const uncle = new Host.Layer(88, doc, group);
    const outside = new Host.Layer(97, doc);
    Object.assign(doc, { layers: [group, outside] });
    group.layers = [inner, uncle];
    inner.layers = [target, sibling];
    return { group, inner, target, sibling, uncle, outside };
};

const strokeFixture = (doc: InstanceType<typeof Host.Document>) => {
    const remove = vi.fn<() => Promise<void>>(() => Promise.resolve());
    const strokePath = vi.fn<(tool: string, pressure: boolean) => Promise<void>>(() => Promise.resolve());
    const add = vi.fn<(name: string, subpaths: unknown) => void>();
    const getByName = vi.fn<(name: string) => { readonly remove: typeof remove; readonly strokePath: typeof strokePath }>(() => ({ remove, strokePath }));
    doc.pathItems.push({ name: 'paintbrushTool 0' });
    Object.assign(doc.pathItems, { add, getByName });
    return { add, getByName, strokePath, remove };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock<unknown>(import('adobe:photoshop'), async () => {
    const loaded = await import('#/host');
    return loaded.Host.module;
});

describe('toolbar action options', () => {
    it.effect('describes writable scalar, measure, choice and nested options with complete locators, omitting unsupported objects', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const controls = yield* toolbar.options.describe([['toolbar', 'tool']]);
            assert.sameDeepMembers(
                [...controls],
                [
                    {
                        kind: 'toggle',
                        value: { _tag: 'bool', value: true },
                        label: { text: 'smoothing' },
                        locator: [
                            ['toolbar', 'tool'],
                            ['brushOptions', 'smoothing'],
                        ],
                    },
                    {
                        kind: 'number',
                        value: { _tag: 'real', value: 54 },
                        label: { text: 'opacity' },
                        locator: [
                            ['toolbar', 'tool'],
                            ['brushOptions', 'opacity'],
                        ],
                    },
                    {
                        kind: 'text',
                        value: { _tag: 'text', value: 'Architectural' },
                        label: { text: 'name' },
                        locator: [
                            ['toolbar', 'tool'],
                            ['brushOptions', 'name'],
                        ],
                    },
                    {
                        kind: 'measure',
                        value: { _tag: 'real', value: 19 },
                        label: { text: 'size' },
                        locator: [
                            ['toolbar', 'tool'],
                            ['brushOptions', 'size'],
                        ],
                    },
                    {
                        kind: 'choice',
                        selected: 'attribute',
                        value: { _tag: 'text', value: 'normal' },
                        label: { text: 'mode' },
                        locator: [
                            ['toolbar', 'tool'],
                            ['brushOptions', 'mode'],
                        ],
                    },
                    {
                        kind: 'measure',
                        value: { _tag: 'real', value: 37 },
                        label: { text: 'scatter' },
                        locator: [
                            ['toolbar', 'tool'],
                            ['brushOptions', 'advanced'],
                            ['dynamics', 'scatter'],
                        ],
                    },
                    {
                        kind: 'number',
                        value: { _tag: 'real', value: 4 },
                        label: { text: 'jitter' },
                        locator: [
                            ['toolbar', 'tool'],
                            ['brushOptions', 'advanced'],
                            ['dynamics', 'jitter'],
                        ],
                    },
                ],
            );
        }),
    );

    it.effect.each([
        { path: ['smoothing'], to: false, expected: { smoothing: false } },
        { path: ['opacity'], to: 76, expected: { opacity: 76 } },
        { path: ['name'], to: 'Retouch', expected: { name: 'Retouch' } },
        { path: ['size'], to: 26, expected: { size: { _unit: 'pixelsUnit', _value: 26 } } },
        { path: ['mode'], to: 'multiply', expected: { mode: { _enum: 'blendMode', _value: 'multiply' } } },
        { path: ['advanced', 'scatter'], to: 11, expected: { advanced: { _obj: 'dynamics', scatter: { _unit: 'percentUnit', _value: 11 }, jitter: 4 } } },
    ] as const)('writes $path with its own representation and preserves nested siblings', ({ path, to, expected }) =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.action.batchPlay.mockResolvedValueOnce([{ currentToolOptions: OPTIONS }]).mockResolvedValueOnce([{}]);
            yield* toolbar.options.operate('paintbrushTool', path, to);
            assert.deepStrictEqual(host.action.batchPlay.mock.calls[1], [[{ _obj: 'set', _target: [{ _ref: 'paintbrushTool' }], to: { _obj: 'brushOptions', ...expected } }], {}]);
        }),
    );

    it.effect.each([
        { path: ['missing'], subject: 'option of brushOptions', query: 'missing' },
        { path: ['advanced', 'missing'], subject: 'option of dynamics', query: 'missing' },
        { path: ['opacity', 'value'], subject: 'option of brushOptions', query: 'opacity' },
    ] as const)('rejects lookup of $path before sending a set command', ({ path, subject, query }) =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const error = yield* Effect.flip(toolbar.options.operate('paintbrushTool', path, 12));
            assert.instanceOf(error, SearchError);
            assert.deepStrictEqual([error.subject, error.query], [subject, Option.some(query)]);
            assert.strictEqual(host.action.batchPlay.mock.calls.length, 1);
            assert.strictEqual(host.core.executeAsModal.mock.calls.length, 0);
        }),
    );

    it.effect.each([
        { path: ['smoothing'], to: 'false' },
        { path: ['size'], to: '10' },
        { path: ['mode'], to: 1 },
        { path: ['unknown'], to: {} },
    ] as const)('rejects incompatible $path values without opening a modal scope', ({ path, to }) =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.action.batchPlay.mockResolvedValue([{ currentToolOptions: OPTIONS }]);
            const error = yield* Effect.flip(toolbar.options.operate('paintbrushTool', path, to));
            assert.instanceOf(error, ObjectModelError);
            assert.strictEqual(error.reason._tag, 'Invalid');
            assert.strictEqual(host.core.executeAsModal.mock.calls.length, 0);
        }),
    );
});

describe('canvas', () => {
    it.effect('subtracts the view origin from the far corner to get the frame size and retains its affine transform', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.action.batchPlay.mockResolvedValue([{ viewInfo: { activeView: { globalBounds: { left: -17, top: 31, right: 289, bottom: 179 } } } }, { viewTransform: [2, 0.3, -0.4, 1.7, -31, 6] }]);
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

    it.effect('does not ask Photoshop for view properties when there is no active document', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.app.activeDocument = null;
            assert.deepStrictEqual(yield* toolbar.canvas.view, Option.none());
            assert.strictEqual(host.action.batchPlay.mock.calls.length, 0);
        }),
    );

    it.effect.each([
        { modifiers: [], mode: 'set' },
        { modifiers: ['shift'], mode: 'addTo' },
        { modifiers: ['option'], mode: 'subtractFrom' },
        { modifiers: ['option', 'shift'], mode: 'intersectWith' },
    ] as const)('draws a reversed rectangle with selection mode $mode', ({ modifiers, mode }) =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const receipt = yield* toolbar.canvas.apply({ pointer: [95, 83], path: [[19, 23]], modifiers });
            assert.deepStrictEqual(host.doc.selection.selectRectangle.mock.calls, [[{ left: 19, top: 23, right: 95, bottom: 83 }, mode]]);
            assert.deepStrictEqual(receipt, { member: 'Selection.selectRectangle', approximated: [] });
        }),
    );

    it.effect('routes ellipse selection to its own host method and polygon selection retains all path vertices', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.core.getActiveTool.mockResolvedValueOnce({ classId: 'marqueeEllipTool', key: 'ellipse', title: 'Ellipse' }).mockResolvedValueOnce({ classId: 'lassoTool', key: 'lasso', title: 'Lasso' });
            const ellipse = yield* toolbar.canvas.apply({ pointer: [12, 17], path: [[75, 36]], modifiers: [] });
            const polygon = yield* toolbar.canvas.apply({
                pointer: [91, 17],
                path: [
                    [35, 61],
                    [24, 10],
                ],
                modifiers: ['shift'],
            });
            assert.deepStrictEqual(host.doc.selection.selectEllipse.mock.calls, [[{ left: 12, top: 17, right: 75, bottom: 36 }, 'set']]);
            assert.deepStrictEqual(host.doc.selection.selectPolygon.mock.calls, [
                [
                    [
                        { x: 91, y: 17 },
                        { x: 35, y: 61 },
                        { x: 24, y: 10 },
                    ],
                    'addTo',
                ],
            ]);
            assert.deepStrictEqual([ellipse.member, polygon.member], ['Selection.selectEllipse', 'Selection.selectPolygon']);
            assert.strictEqual(host.doc.selection.selectRectangle.mock.calls.length, 0);
        }),
    );

    it.effect('translates each selected layer by the signed endpoint displacement and reports unsupported input features', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.core.getActiveTool.mockResolvedValue({ classId: 'moveTool', key: 'move', title: 'Move' });
            const first = new Host.Layer(37, host.doc);
            const second = new Host.Layer(54, host.doc);
            const untouched = new Host.Layer(68, host.doc);
            host.doc.layers = [first, second, untouched];
            host.doc.activeLayers = [first, second];
            const receipt = yield* toolbar.canvas.apply({
                pointer: [37, 24],
                path: [
                    [100, 8],
                    [12, 91],
                ],
                modifiers: ['shift'],
                hold: Duration.millis(33),
            });
            assert.deepStrictEqual([first.translate.mock.calls, second.translate.mock.calls, untouched.translate.mock.calls], [[[-25, 67]], [[-25, 67]], []]);
            assert.deepStrictEqual(receipt, { member: 'Layer.translate', approximated: ['timing', 'modifiers'] });
        }),
    );

    it.effect.each([
        { pressure: 0.8, taper: true, approximated: ['pressure as a taper', 'tilt', 'modifiers'] },
        { pressure: 0.25, taper: false, approximated: ['tilt', 'modifiers'] },
    ])('draws a temporary stroke, preserving every point, with taper=$taper and removes it', ({ pressure, taper, approximated }) =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.core.getActiveTool.mockResolvedValue({ classId: 'paintbrushTool', key: 'brush', title: 'Brush' });
            const { add, getByName, strokePath, remove } = strokeFixture(host.doc);
            const receipt = yield* toolbar.canvas.apply({ pointer: [17, 23, 0.25, 0.1, 0.4], path: [[99, 71, pressure, -0.2, 0.4]], modifiers: ['command'] });
            assert.deepStrictEqual(structuredClone(add.mock.calls), [
                [
                    'paintbrushTool 1',
                    [
                        {
                            closed: false,
                            operation: 'xor',
                            entireSubPath: [
                                { anchor: [17, 23], leftDirection: [17, 23], rightDirection: [17, 23], kind: 'cornerPoint' },
                                { anchor: [99, 71], leftDirection: [99, 71], rightDirection: [99, 71], kind: 'cornerPoint' },
                            ],
                        },
                    ],
                ],
            ]);
            assert.deepStrictEqual(getByName.mock.calls, [['paintbrushTool 1']]);
            assert.deepStrictEqual(strokePath.mock.calls, [['paintbrushTool', taper]]);
            assert.strictEqual(remove.mock.calls.length, 1);
            assert.deepStrictEqual(receipt, { member: 'PathItem.strokePath paintbrushTool', approximated });
        }),
    );

    it.effect('removes a temporary stroke path even if Photoshop refuses to stroke it', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.core.getActiveTool.mockResolvedValue({ classId: 'paintbrushTool', key: 'brush', title: 'Brush' });
            const { strokePath, remove } = strokeFixture(host.doc);
            strokePath.mockRejectedValue(new Error('stroke refused'));
            const error = yield* Effect.flip(toolbar.canvas.apply({ pointer: [17, 23], path: [[99, 71]], modifiers: [] }));
            assert.instanceOf(error, ObjectModelError);
            assert.deepStrictEqual([error.reason._tag, error.subject], ['Refused', 'strokePath of path paintbrushTool 1 with paintbrushTool']);
            assert.deepStrictEqual(strokePath.mock.calls, [['paintbrushTool', false]]);
            assert.strictEqual(remove.mock.calls.length, 1);
        }),
    );

    it.effect('fails drawing an unsupported tool with its identifier without entering a modal scope', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.core.getActiveTool.mockResolvedValue({ classId: 'unsupportedTool', key: 'unsupported', title: 'Unsupported' });
            const error = yield* Effect.flip(toolbar.canvas.apply({ pointer: [17, 19], modifiers: [] }));
            assert.instanceOf(error, SearchError);
            assert.deepStrictEqual(error.query, Option.some('unsupportedTool'));
            assert.strictEqual(host.core.executeAsModal.mock.calls.length, 0);
        }),
    );
});

describe('PNG render', () => {
    it.effect('isolates a nested layer in a temporary duplicate, preserves its ancestors, crops to its bounds and saves a PNG copy', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const source = tree(host.doc);
            const duplicate = new Host.Document(209);
            const copied = tree(duplicate);
            host.doc.duplicate.mockResolvedValue(duplicate);
            yield* render(yield* Host.requested('/document[@id=41]/layer[@id=63]'), FILE);
            assert.deepStrictEqual([copied.group.visible, copied.inner.visible, copied.target.visible, copied.sibling.visible, copied.uncle.visible, copied.outside.visible], [true, true, true, false, false, false]);
            assert.deepStrictEqual([source.group.visible, source.inner.visible, source.target.visible, source.sibling.visible, source.uncle.visible, source.outside.visible], [true, true, true, true, true, true]);
            assert.deepStrictEqual(duplicate.crop.mock.calls, [[{ left: 13, top: 21, right: 89, bottom: 134 }]]);
            assert.deepStrictEqual(duplicate.saveAs.png.mock.calls, [[FILE, undefined, true]]);
            assert.deepStrictEqual(host.context.hostControl.registerAutoCloseDocument.mock.calls, [[209]]);
            assert.strictEqual(duplicate.closeWithoutSaving.mock.calls.length, 0);
            assert.strictEqual(host.doc.saveAs.png.mock.calls.length, 0);
        }).pipe(Effect.provide(Photoshop.layer)),
    );

    it.effect('exports an entire document without cropping or hiding layers', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const duplicate = new Host.Document(209);
            const copied = tree(duplicate);
            host.doc.duplicate.mockResolvedValue(duplicate);
            yield* render(yield* Host.requested('/document[@id=41]'), FILE);
            assert.deepStrictEqual([copied.group.visible, copied.inner.visible, copied.target.visible, copied.sibling.visible, copied.uncle.visible, copied.outside.visible], [true, true, true, true, true, true]);
            assert.strictEqual(duplicate.crop.mock.calls.length, 0);
            assert.deepStrictEqual(duplicate.saveAs.png.mock.calls, [[FILE, undefined, true]]);
        }).pipe(Effect.provide(Photoshop.layer)),
    );

    it.effect('closes the duplicate without saving if auto-close registration fails and never exports it', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const duplicate = new Host.Document(209);
            host.doc.duplicate.mockResolvedValue(duplicate);
            host.context.hostControl.registerAutoCloseDocument.mockRejectedValue(new Error('no modal ownership'));
            const error = yield* Effect.flip(render(yield* Host.requested('/document[@id=41]'), FILE));
            assert.instanceOf(error, ObjectModelError);
            assert.deepStrictEqual([error.reason._tag, error.subject], ['Refused', 'registerAutoCloseDocument of document 209']);
            assert.strictEqual(duplicate.closeWithoutSaving.mock.calls.length, 1);
            assert.strictEqual(duplicate.saveAs.png.mock.calls.length, 0);
            assert.strictEqual(host.doc.closeWithoutSaving.mock.calls.length, 0);
        }).pipe(Effect.provide(Photoshop.layer)),
    );
});
