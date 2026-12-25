import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { Array, Cause, Effect, HashMap, Order, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeLocator = Schema.encodeSync(InterfaceDescription.LocatorPath);
const decodeTree = Schema.decodeUnknownSync(InterfaceTree);
const encodeTree = Schema.encodeSync(InterfaceTree);

// --- [FIXTURES] ------------------------------------------------------------------------

const TOOLBAR = [['toolbar', 'tool']] as const;
const CHOICE = Array.append(TOOLBAR, ['choice', 'tool'] as const);
const SELECT = Array.append(TOOLBAR, ['tool', 'select'] as const);
const PEN = Array.append(TOOLBAR, ['tool', 'pen'] as const);
const HAND = Array.append(TOOLBAR, ['tool', 'hand'] as const);
const CANVAS = Array.append(TOOLBAR, ['region', 'canvas'] as const);
const PANEL = [['panel', 'options']] as const;
const MENU = [['menu', 'document']] as const;
const FILE = Array.append(MENU, ['action', 'new'] as const);
const HOLDING = ['rectangle-2'];
const interning = (refs: HashMap.HashMap<string, number>) => (locators: readonly string[]) => Effect.succeed(HashMap.filter(refs, (_, locator) => locators.includes(locator)));

// --- [TESTS] ---------------------------------------------------------------------------

describe('InterfaceDescription schema', () => {
    it('writes a locator as the role and identifier of each segment, outermost first', () => {
        const json = [
            { key: { identifier: { value: 'tool' } }, role: 'toolbar' },
            { key: { identifier: { value: 'pen' } }, role: 'tool' },
        ];
        assert.deepStrictEqual(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(encodeLocator(PEN)), json);
        assert.deepStrictEqual(Schema.decodeSync(InterfaceDescription.LocatorPath)(Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))(json)), PEN);
    });

    const root = { locator: TOOLBAR, kind: 'toolbar', controls: [] } as const;
    const choice = { locator: CHOICE, kind: 'choice' } as const;

    it.each([
        { name: 'a repeated container locator', containers: [root, { locator: structuredClone(TOOLBAR), kind: 'panel', controls: [] }], expected: 'one locator per container, control, and option' },
        { name: 'a control repeating its container locator', containers: [{ ...root, controls: [{ kind: 'action', locator: structuredClone(TOOLBAR) }] }], expected: 'one locator per container, control, and option' },
        { name: 'an option repeating its control locator', containers: [{ ...root, controls: [{ ...choice, options: [{ locator: structuredClone(CHOICE), label: 'Duplicate' }] }] }], expected: 'one locator per container, control, and option' },
        { name: 'a parent listed after its child', containers: [{ locator: PANEL, parent: TOOLBAR, kind: 'panel', controls: [] }, root], expected: 'each container after its parent' },
        { name: 'a container inside itself', containers: [{ locator: TOOLBAR, parent: TOOLBAR, kind: 'toolbar', controls: [] }], expected: 'each container after its parent' },
    ] as const)('refuses $name', ({ containers, expected }) => {
        const failure = Schema.decodeResult(Schema.toType(InterfaceDescription))({ containers }).pipe(Result.flip, Result.getOrThrow);
        assert.strictEqual(failure.message, `Expected ${expected}`);
    });

    it.each([
        { name: 'the right button', input: { pointer: [3, 5], button: 'right' } },
        { name: 'relative motion', input: { pointer: [3, 5], by: [3, 2] } },
        { name: 'an unpaired edge', input: { pointer: [3, 5], edge: 'down' } },
        { name: 'a repeated press', input: { pointer: [3, 5], count: 2 } },
    ] as const)('refuses $name on a described canvas', ({ input }) => {
        const failure = Schema.decodeResult(InterfaceDescription.Operation)({ _tag: 'pointer', locator: encodeLocator(CANVAS), input }).pipe(Result.flip, Result.getOrThrow);
        assert.strictEqual(failure.message, 'Expected left press or drag\n  at ["input"]');
    });
});

describe('InterfaceDescription.compose', () => {
    it.effect(
        'replaces the only native container of a kind in place, keeping its frame and nested containers',
        Effect.fnUntraced(function* () {
            const window = { _tag: 'container', ref: 7, locator: 'window', kind: 'window' } as const;
            const title = { _tag: 'control', ref: 8, locator: 'title', kind: 'text' } as const;
            const menu = { _tag: 'container', ref: 43, locator: 'menu', kind: 'menu' } as const;
            const dialog = { _tag: 'container', ref: 44, locator: 'dialog', kind: 'dialog' } as const;
            const toolbar = {
                _tag: 'container',
                kind: 'toolbar',
                window: 7,
                frame: [
                    [15, 22],
                    [63, 80],
                ],
                modal: true,
                prompting: true,
                layer: 4,
                focused: true,
            } as const;
            const accessible = decodeTree({ sequence: 13, elements: [{ ...window, children: [title, { ...toolbar, ref: 41, locator: 'oldToolbar', children: [{ _tag: 'control', ref: 42, locator: 'oldButton', kind: 'action' }, menu] }] }, dialog] });
            const description = InterfaceDescription.make({
                containers: [
                    { locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice', options: [{ locator: PEN, label: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw' }], opens: PANEL }] },
                    { locator: PANEL, parent: TOOLBAR, kind: 'panel', title: 'Tool settings', controls: [] },
                ],
            });
            const refs = HashMap.make([encodeLocator(TOOLBAR), 4_294_967_391], [encodeLocator(CHOICE), 4_294_967_406], [encodeLocator(PEN), 4_294_967_427], [encodeLocator(PANEL), 4_294_967_453]);
            const { model, sourcePaths } = yield* InterfaceDescription.compose(accessible, description, interning(refs));

            assert.deepStrictEqual(encodeTree(model), {
                sequence: 13,
                elements: [
                    {
                        ...window,
                        children: [
                            title,
                            {
                                ...toolbar,
                                ref: 4_294_967_391,
                                locator: encodeLocator(TOOLBAR),
                                children: [
                                    { _tag: 'control', ref: 4_294_967_406, locator: encodeLocator(CHOICE), kind: 'choice', opens: 4_294_967_453, children: [{ _tag: 'option', ref: 4_294_967_427, label: 'Pen', shortcut: { key: 'p' }, help: 'Draw' }] },
                                    menu,
                                    { _tag: 'container', ref: 4_294_967_453, locator: encodeLocator(PANEL), kind: 'panel', title: 'Tool settings' },
                                ],
                            },
                        ],
                    },
                    dialog,
                ],
            });
            assert.deepStrictEqual(HashMap.toEntries(sourcePaths).toSorted(Order.mapInput(Order.Number, ([ref]: readonly [number, unknown]) => ref)), [
                [4_294_967_391, TOOLBAR],
                [4_294_967_406, CHOICE],
                [4_294_967_427, PEN],
                [4_294_967_453, PANEL],
            ]);
        }),
    );

    it.effect(
        'keeps native containers when several share the described kind',
        Effect.fnUntraced(function* () {
            const native = [
                { _tag: 'container', ref: 5, locator: 'top', kind: 'toolbar' },
                { _tag: 'container', ref: 6, locator: 'side', kind: 'toolbar' },
            ];
            const { model } = yield* InterfaceDescription.compose(decodeTree({ sequence: 2, elements: native }), InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [] }] }), interning(HashMap.make([encodeLocator(TOOLBAR), 31])));
            assert.deepStrictEqual<unknown>(encodeTree(model).elements, [...native, { _tag: 'container', ref: 31, locator: encodeLocator(TOOLBAR), kind: 'toolbar' }]);
        }),
    );

    it.effect(
        'keeps a native container when two described ones compete for it',
        Effect.fnUntraced(function* () {
            const native = { _tag: 'container', ref: 3, locator: 'native panel', kind: 'panel' };
            const properties = [['panel', 'properties']] as const;
            const described = InterfaceDescription.make({
                containers: [
                    { locator: PANEL, kind: 'panel', controls: [] },
                    { locator: properties, kind: 'panel', controls: [] },
                ],
            });
            const { model } = yield* InterfaceDescription.compose(decodeTree({ sequence: 1, elements: [native] }), described, interning(HashMap.make([encodeLocator(PANEL), 20], [encodeLocator(properties), 30])));
            assert.deepStrictEqual<unknown>(encodeTree(model).elements, [native, { _tag: 'container', ref: 20, locator: encodeLocator(PANEL), kind: 'panel' }, { _tag: 'container', ref: 30, locator: encodeLocator(properties), kind: 'panel' }]);
        }),
    );

    it.effect(
        'places a container at the root when nothing describes its parent',
        Effect.fnUntraced(function* () {
            const described = InterfaceDescription.make({ containers: [{ locator: PANEL, parent: MENU, kind: 'panel', controls: [] }] });
            const { model } = yield* InterfaceDescription.compose(InterfaceTree.make({ sequence: 2 }), described, interning(HashMap.make([encodeLocator(PANEL), 49], [encodeLocator(MENU), 57])));
            assert.deepStrictEqual(encodeTree(model).elements, [{ _tag: 'container', ref: 49, locator: encodeLocator(PANEL), kind: 'panel' }]);
        }),
    );

    it.effect(
        'keeps the path of a container a control opens, though nothing describes it yet',
        Effect.fnUntraced(function* () {
            const described = InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice', opens: MENU }] }] });
            const { model, sourcePaths } = yield* InterfaceDescription.compose(InterfaceTree.make({ sequence: 2 }), described, interning(HashMap.make([encodeLocator(TOOLBAR), 31], [encodeLocator(CHOICE), 37], [encodeLocator(MENU), 57])));
            assert.deepStrictEqual(encodeTree(model).elements, [{ _tag: 'container', ref: 31, locator: encodeLocator(TOOLBAR), kind: 'toolbar', children: [{ _tag: 'control', ref: 37, locator: encodeLocator(CHOICE), kind: 'choice', opens: 57 }] }]);
            assertSome(HashMap.get(sourcePaths, 57), MENU);
        }),
    );

    it.effect.each([
        { name: 'drops the shortcut and help of the tool it replaces', pointer: { tool: 'Pen' }, expected: { tool: 'Pen', holding: HOLDING } },
        { name: 'keeps the tool when only what it holds changes', pointer: { holding: ['circle'] }, expected: { tool: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Choose shapes', holding: ['circle'] } },
    ] as const)(
        '$name, beside the native cursor and dragging frame',
        Effect.fnUntraced(function* ({ pointer, expected }) {
            const native = {
                cursor: { _tag: 'system', name: 'crosshair' },
                draggingFrame: [
                    [4, 9],
                    [20, 17],
                ],
            } as const;
            const nativePointer = InterfaceTree.Pointer.make({ tool: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Choose shapes', holding: HOLDING, ...native });
            const { model } = yield* InterfaceDescription.compose(InterfaceTree.make({ sequence: 8, pointer: nativePointer }), InterfaceDescription.make({ containers: [], pointer }), interning(HashMap.empty()));
            assert.deepStrictEqual(model.pointer, { ...expected, ...native });
        }),
    );

    it.effect(
        'refuses a description whose locator takes no reference, naming the locator',
        Effect.fnUntraced(function* () {
            const description = InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice' }] }] });
            const failed = yield* Effect.flip(InterfaceDescription.compose(InterfaceTree.make({ sequence: 1 }), description, interning(HashMap.make([encodeLocator(TOOLBAR), 99]))));
            assertInstanceOf(failed, Cause.NoSuchElementError);
            assert.strictEqual(failed.message, `no reference for ${encodeLocator(CHOICE)}`);
        }),
    );
});

describe('InterfaceDescription.applyTools', () => {
    it('fills what the host left out of each tool and adds each toolbar tool once', () => {
        const description = InterfaceDescription.make({
            containers: [
                {
                    locator: TOOLBAR,
                    kind: 'toolbar',
                    controls: [
                        {
                            locator: CHOICE,
                            label: { text: 'tool' },
                            kind: 'choice',
                            selected: 'attribute',
                            value: { _tag: 'text', value: 'pen' },
                            options: [
                                { locator: SELECT, label: 'Selection (live)', shortcut: { key: 's', modifiers: ['option'] } },
                                { locator: PEN, label: 'pen' },
                            ],
                        },
                    ],
                },
            ],
            pointer: { tool: 'pen', help: 'Live hint', holding: HOLDING },
        });
        const decorated = InterfaceDescription.applyTools(description, {
            tools: HashMap.make(['select', { label: 'Selection (static)', shortcut: { key: 'v', modifiers: [] } }], ['pen', { label: 'Pencil', shortcut: { key: 'b', modifiers: ['shift'] }, help: 'Static hint' }], ['hand', { label: 'Hand' }], ['eraser', { label: 'Eraser' }]),
            toolbar: [
                ['hand', 'select'],
                ['hand', 'unknown'],
            ],
        });
        assert.deepStrictEqual(decorated, {
            containers: [
                {
                    locator: TOOLBAR,
                    kind: 'toolbar',
                    controls: [
                        {
                            locator: CHOICE,
                            label: { text: 'tool' },
                            kind: 'choice',
                            selected: 'attribute',
                            value: { _tag: 'text', value: 'Pencil' },
                            options: [
                                { locator: SELECT, label: 'Selection (live)', shortcut: { key: 's', modifiers: ['option'] } },
                                { locator: PEN, label: 'Pencil', shortcut: { key: 'b', modifiers: ['shift'] }, help: 'Static hint' },
                                { locator: HAND, label: 'Hand' },
                                { locator: Array.append(TOOLBAR, ['tool', 'unknown'] as const), label: 'unknown' },
                            ],
                        },
                    ],
                },
            ],
            pointer: { tool: 'Pencil', shortcut: { key: 'b', modifiers: ['shift'] }, help: 'Live hint', holding: HOLDING },
        });
    });

    it('keeps the id a host without a listing selects its tool by', () => {
        const described = InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice', value: { _tag: 'text', value: 'pen' } }] }], pointer: { tool: 'Brush' } });
        assert.deepStrictEqual(InterfaceDescription.applyTools(described, { tools: HashMap.make(['pen', { label: 'Static Pen', shortcut: { key: 'p', modifiers: [] } }]), toolbar: [['pen']] }), {
            containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice', value: { _tag: 'text', value: 'pen' }, options: [{ locator: PEN, label: 'Static Pen', shortcut: { key: 'p', modifiers: [] } }] }] }],
            pointer: { tool: 'Brush', shortcut: { key: 'p', modifiers: [] } },
        });
    });

    it('leaves a choice outside the toolbar as it was', () => {
        const described = InterfaceDescription.make({ containers: [{ locator: MENU, kind: 'menu', controls: [{ locator: FILE, kind: 'choice', options: [{ locator: Array.append(MENU, ['item', 'pen'] as const), label: 'pen' }] }] }] });
        assert.deepStrictEqual(InterfaceDescription.applyTools(described, { tools: HashMap.make(['pen', { label: 'Pencil' }]), toolbar: [['pen']] }), described);
    });
});
