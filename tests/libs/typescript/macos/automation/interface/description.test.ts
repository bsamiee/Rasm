import { assert, describe, it, vi } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertSome } from '@effect/vitest/utils';
import type { Action } from '@rasm/macos-automation/action';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Element } from '@rasm/macos-automation/interface/element';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Effect, Formatter, HashMap, Option, Order, Ref, Result, Schema, Stream, Struct } from 'effect';
import { RpcTest } from 'effect/rpc';
import { TestConsole } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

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
const TOOLS = [
    { id: 'select', label: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
    { id: 'pen', label: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
    { id: 'hand', label: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeLocator = Schema.encodeSync(InterfaceDescription.LocatorPath);
const decodeTree = Schema.decodeUnknownSync(Element.InterfaceTree);
const encodeTree = Schema.encodeSync(Element.InterfaceTree);

const interning = (refs: HashMap.HashMap<string, number>) => (locators: readonly string[]) => Effect.forEach(locators, (locator) => refs.pipe(HashMap.get(locator), Effect.fromOption));

const stated = (failure: unknown) => {
    assertInstanceOf(failure, SearchError);
    return Struct.pick(failure, ['subject', 'reason', 'query', 'candidates']);
};

const toolbarSource = Effect.fnUntraced(function* (script: readonly (typeof TOOLS)[number][] = []) {
    const held = yield* Ref.make<(typeof TOOLS)[number]>(TOOLS[0]);
    return {
        held,
        source: InterfaceDescription.fromToolbar({
            current: Ref.get(held),
            listed: Effect.succeed(TOOLS),
            select: (id) =>
                Array.findFirst(TOOLS, (tool) => tool.id === id && id !== 'hand').pipe(
                    Option.map((tool) => Ref.set(held, tool)),
                    Effect.transposeOption,
                ),
            changes: Stream.mapEffect(Stream.fromIterable(script), (tool) => Ref.set(held, tool)),
            pointer: Effect.succeed({ holding: HOLDING }),
        }),
    };
});

const recordingSource = (root: typeof InterfaceDescription.LocatorPath.Type, kind: InterfaceDescription['containers'][number]['kind'], operated: Ref.Ref<readonly (typeof InterfaceDescription.Operation.Type)[]>) => ({
    roots: Effect.succeed([root]),
    describe: ({ within }: { readonly within?: typeof InterfaceDescription.LocatorPath.Type }) => Effect.succeed(InterfaceDescription.make({ containers: [{ locator: within ?? root, kind, controls: [] }] })),
    operate: (operation: typeof InterfaceDescription.Operation.Type) => Ref.update(operated, Array.append(operation)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        assert.include(failure.message, expected);
    });

    it.each([
        { name: 'the right button', input: { pointer: [3, 5], button: 'right' } },
        { name: 'relative motion', input: { pointer: [3, 5], by: [3, 2] } },
        { name: 'an unpaired edge', input: { pointer: [3, 5], edge: 'down' } },
        { name: 'a repeated press', input: { pointer: [3, 5], count: 2 } },
    ] as const)('refuses $name on a described canvas', ({ input }) => {
        const failure = Schema.decodeResult(InterfaceDescription.Operation)({ _tag: 'pointer', locator: encodeLocator(CANVAS), input }).pipe(Result.flip, Result.getOrThrow);
        assert.include(failure.message, 'left press or drag');
    });
});

describe('InterfaceDescription.compose', () => {
    it.effect(
        'replaces the only native container of a kind in place, keeping its frame and nested containers',
        Effect.fnUntraced(function* () {
            const accessible = decodeTree({
                sequence: 13,
                elements: [
                    {
                        _tag: 'container',
                        ref: 7,
                        locator: 'window',
                        kind: 'window',
                        children: [
                            { _tag: 'control', ref: 8, locator: 'title', kind: 'text' },
                            {
                                _tag: 'container',
                                ref: 41,
                                locator: 'oldToolbar',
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
                                children: [
                                    { _tag: 'control', ref: 42, locator: 'oldButton', kind: 'action' },
                                    { _tag: 'container', ref: 43, locator: 'menu', kind: 'menu' },
                                ],
                            },
                        ],
                    },
                    { _tag: 'container', ref: 44, locator: 'dialog', kind: 'dialog' },
                ],
            });
            const description = InterfaceDescription.make({
                containers: [
                    { locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice', options: [{ locator: PEN, label: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw' }], opens: PANEL }] },
                    { locator: PANEL, parent: TOOLBAR, kind: 'panel', title: 'Tool settings', controls: [] },
                ],
            });
            const refs = HashMap.make([encodeLocator(TOOLBAR), 4_294_967_391], [encodeLocator(CHOICE), 4_294_967_406], [encodeLocator(PEN), 4_294_967_427], [encodeLocator(PANEL), 4_294_967_453]);
            const { model, routes } = yield* InterfaceDescription.compose(accessible, description, interning(refs));

            assert.deepStrictEqual(encodeTree(model), {
                sequence: 13,
                elements: [
                    {
                        _tag: 'container',
                        ref: 7,
                        locator: 'window',
                        kind: 'window',
                        children: [
                            { _tag: 'control', ref: 8, locator: 'title', kind: 'text' },
                            {
                                _tag: 'container',
                                ref: 4_294_967_391,
                                locator: encodeLocator(TOOLBAR),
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
                                children: [
                                    { _tag: 'control', ref: 4_294_967_406, locator: encodeLocator(CHOICE), kind: 'choice', opens: 4_294_967_453, children: [{ _tag: 'option', ref: 4_294_967_427, label: 'Pen', shortcut: { key: 'p' }, help: 'Draw' }] },
                                    { _tag: 'container', ref: 43, locator: 'menu', kind: 'menu' },
                                    { _tag: 'container', ref: 4_294_967_453, locator: encodeLocator(PANEL), kind: 'panel', title: 'Tool settings' },
                                ],
                            },
                        ],
                    },
                    { _tag: 'container', ref: 44, locator: 'dialog', kind: 'dialog' },
                ],
            });
            assert.deepStrictEqual(HashMap.toEntries(routes).toSorted(Order.mapInput(Order.Number, ([ref]: readonly [number, unknown]) => ref)), [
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
            const { model } = yield* InterfaceDescription.compose(Element.InterfaceTree.make({ sequence: 2 }), described, interning(HashMap.make([encodeLocator(PANEL), 49], [encodeLocator(MENU), 57])));
            assert.deepStrictEqual(encodeTree(model).elements, [{ _tag: 'container', ref: 49, locator: encodeLocator(PANEL), kind: 'panel' }]);
        }),
    );

    it.effect(
        'routes a container a control opens though nothing describes it yet',
        Effect.fnUntraced(function* () {
            const described = InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice', opens: MENU }] }] });
            const { model, routes } = yield* InterfaceDescription.compose(Element.InterfaceTree.make({ sequence: 2 }), described, interning(HashMap.make([encodeLocator(TOOLBAR), 31], [encodeLocator(CHOICE), 37], [encodeLocator(MENU), 57])));
            assert.deepStrictEqual(encodeTree(model).elements, [{ _tag: 'container', ref: 31, locator: encodeLocator(TOOLBAR), kind: 'toolbar', children: [{ _tag: 'control', ref: 37, locator: encodeLocator(CHOICE), kind: 'choice', opens: 57 }] }]);
            assertSome(HashMap.get(routes, 57), MENU);
        }),
    );

    it.effect.each([
        { name: 'drops the shortcut and help of the tool it replaces', pointer: { tool: 'Pen' }, expected: { tool: 'Pen', holding: HOLDING } },
        { name: 'keeps the tool when only what it holds changes', pointer: { holding: ['circle'] }, expected: { tool: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Choose shapes', holding: ['circle'] } },
    ] as const)(
        '$name, beside the native cursor and dragging frame',
        Effect.fnUntraced(function* ({ pointer, expected }) {
            const nativePointer = Element.Pointer.make({
                tool: 'Selection',
                shortcut: { key: 'v', modifiers: ['shift'] },
                help: 'Choose shapes',
                holding: HOLDING,
                cursor: { _tag: 'system', name: 'crosshair' },
                draggingFrame: [
                    [4, 9],
                    [20, 17],
                ],
            });
            const { model } = yield* InterfaceDescription.compose(Element.InterfaceTree.make({ sequence: 8, pointer: nativePointer }), InterfaceDescription.make({ containers: [], pointer }), () => Effect.succeed([]));
            assert.deepStrictEqual(model.pointer, {
                ...expected,
                cursor: { _tag: 'system', name: 'crosshair' },
                draggingFrame: [
                    [4, 9],
                    [20, 17],
                ],
            });
        }),
    );

    it.effect(
        'refuses fewer references than locators',
        Effect.fnUntraced(function* () {
            const description = InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice' }] }] });
            const failed = yield* Effect.flip(InterfaceDescription.compose(Element.InterfaceTree.make({ sequence: 1 }), description, () => Effect.succeed([99])));
            assertInstanceOf(failed, Cause.NoSuchElementError);
            assert.match(failed.message, /1 references for 2 locators/v);
        }),
    );
});

describe('InterfaceDescription.fromToolbar', () => {
    it.effect(
        'describes the active tool as the host reads it, over its listing',
        Effect.fnUntraced(function* () {
            const source = InterfaceDescription.fromToolbar({ current: Effect.succeed({ id: 'pen', label: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] } }), listed: Effect.succeed(TOOLS), select: () => Effect.void, pointer: Effect.succeed({ holding: HOLDING }) });
            assert.deepStrictEqual(yield* source.roots, [TOOLBAR]);
            assert.deepStrictEqual(yield* source.describe({ within: TOOLBAR }), {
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
                                value: { _tag: 'text', value: 'Live Pen' },
                                options: [
                                    { locator: SELECT, label: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
                                    { locator: PEN, label: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] }, help: 'Draw a path' },
                                    { locator: HAND, label: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
                                ],
                            },
                        ],
                    },
                ],
                pointer: { tool: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] }, holding: HOLDING },
            });
        }),
    );

    it.effect(
        'refuses a description within another root',
        Effect.fnUntraced(function* () {
            const { source } = yield* toolbarSource();
            assert.deepStrictEqual(stated(yield* Effect.flip(source.describe({ within: PANEL }))), { subject: 'toolbar container', reason: { _tag: 'Missing' }, query: Option.some(Formatter.format(PANEL)), candidates: [Formatter.format(TOOLBAR)] });
        }),
    );

    it.effect.each([
        { name: 'its option', press: { _tag: 'press', locator: PEN } },
        { name: 'its label in the choice', press: { _tag: 'press', locator: CHOICE, to: 'Pen' } },
    ] as const)(
        'selects a listed tool by $name',
        Effect.fnUntraced(function* ({ press }) {
            const { held, source } = yield* toolbarSource();
            yield* source.operate(press);
            assert.strictEqual((yield* Ref.get(held)).id, 'pen');
        }),
    );

    it.effect(
        'refuses a selection the host reads back as another tool',
        Effect.fnUntraced(function* () {
            const { source } = yield* toolbarSource();
            assert.deepStrictEqual(stated(yield* Effect.flip(source.operate({ _tag: 'press', locator: HAND }))), { subject: 'active tool', reason: { _tag: 'Missing' }, query: Option.some('hand'), candidates: ['select', 'Selection'] });
        }),
    );

    it.effect.each([
        { name: 'a number as the tool of a choice', press: { _tag: 'press', locator: CHOICE, to: 5 }, tag: 'IllegalArgumentError' },
        { name: 'a value for a tool', press: { _tag: 'press', locator: PEN, to: 'Pen' }, tag: 'IllegalArgumentError' },
        { name: 'a press outside its toolbar', press: { _tag: 'press', locator: PANEL }, tag: 'SearchError' },
    ] as const)(
        'refuses $name',
        Effect.fnUntraced(function* ({ press, tag }) {
            const { held, source } = yield* toolbarSource();
            assert.strictEqual((yield* Effect.flip(source.operate(press)))._tag, tag);
            assert.strictEqual((yield* Ref.get(held)).id, 'select');
        }),
    );

    it.effect(
        'states and selects a tool by its id when the host lists none',
        Effect.fnUntraced(function* () {
            const held = yield* Ref.make('pen');
            const source = InterfaceDescription.fromToolbar({
                current: held.pipe(
                    Ref.get,
                    Effect.map((id) => ({ id, label: 'Displayed tool' })),
                ),
                select: (id) => Ref.set(held, id),
            });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls, [{ locator: CHOICE, label: { text: 'tool' }, kind: 'choice', selected: 'attribute', value: { _tag: 'text', value: 'pen' } }]);
            yield* source.operate({ _tag: 'press', locator: CHOICE, to: 'select' });
            assert.strictEqual(yield* Ref.get(held), 'select');
        }),
    );

    it.effect(
        'describes the options of the active tool under its locator',
        Effect.fnUntraced(function* () {
            const source = InterfaceDescription.fromToolbar({
                current: Effect.succeed(TOOLS[1]),
                select: () => Effect.die('unexpected selection'),
                options: { describe: (at) => Effect.succeed([{ locator: Array.append(at, ['number', 'thickness'] as const), kind: 'number', value: { _tag: 'integer', value: 3 } }]), operate: () => Effect.die('unexpected operation') },
            });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls[1], { locator: [...PEN, ['number', 'thickness']], kind: 'number', value: { _tag: 'integer', value: 3 } });
        }),
    );

    it.effect.each([
        { name: 'sets an option of the active tool by its path below the tool', tool: TOOLS[1], outcome: 'set', calls: [['pen', ['stroke', 'thickness'], 27]] },
        { name: 'refuses an option of an inactive tool', tool: TOOLS[0], outcome: { subject: 'current tool option', reason: { _tag: 'Missing' }, query: Option.some('pen'), candidates: ['select'] }, calls: [] },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ tool, outcome, calls }) {
            const operate = vi.fn<(id: string, path: readonly string[], to: unknown) => Effect.Effect<void>>(() => Effect.void);
            const source = InterfaceDescription.fromToolbar({ current: Effect.succeed(tool), select: () => Effect.die('unexpected selection'), options: { describe: () => Effect.succeed([]), operate } });
            const read = yield* Effect.match(source.operate({ _tag: 'press', locator: [...PEN, ['group', 'stroke'], ['number', 'thickness']], to: 27 }), { onSuccess: () => 'set', onFailure: stated });
            assert.deepStrictEqual<unknown>(read, outcome);
            assert.deepStrictEqual<unknown>(operate.mock.calls, calls);
        }),
    );

    it.effect(
        'draws on the canvas in document coordinates, keeping pressure, tilt, and modifiers',
        Effect.fnUntraced(function* () {
            const frame = [
                [10, 20],
                [100, 60],
            ] as const;
            const apply = vi.fn<(input: typeof Action.PointerInput.Type) => Effect.Effect<{ readonly member: string; readonly approximated: readonly ['pressure'] }>>(() => Effect.succeed({ member: 'draw', approximated: ['pressure'] }));
            const source = InterfaceDescription.fromToolbar({ current: Effect.succeed(TOOLS[0]), select: () => Effect.void, canvas: { view: Effect.succeedSome({ frame, transform: [2, -1, 3, 4, 7, -9] }), apply } });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls[1], { locator: CANVAS, kind: 'region', label: { text: 'canvas' }, frame });
            const route = yield* source.operate({
                _tag: 'pointer',
                locator: CANVAS,
                input: {
                    pointer: [13, 25, 0.25, -0.5, 0.7],
                    path: [
                        [9, 23, 0.75, 0.1, -0.6],
                        [16, 19, 0.9, 0.2, -0.3],
                    ],
                    modifiers: ['shift'],
                },
            });
            assert.deepStrictEqual(route, { _tag: 'source', member: 'draw', approximated: ['pressure'] });
            assert.deepStrictEqual(apply.mock.calls, [
                [
                    {
                        pointer: [28, 8, 0.25, -0.5, 0.7],
                        path: [
                            [14, 4, 0.75, 0.1, -0.6],
                            [16, -19, 0.9, 0.2, -0.3],
                        ],
                        modifiers: ['shift'],
                    },
                ],
            ]);
        }),
    );

    it.effect(
        'describes no canvas without an open document',
        Effect.fnUntraced(function* () {
            const source = InterfaceDescription.fromToolbar({ current: Effect.succeed(TOOLS[0]), select: () => Effect.void, canvas: { view: Effect.succeedNone, apply: () => Effect.die('unexpected drawing') } });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls.map(Struct.get('locator')), [CHOICE]);
        }),
    );

    it.effect.each([
        { name: 'without an open document', locator: CANVAS, tag: 'NoSuchElementError' },
        { name: 'outside the canvas', locator: PANEL, tag: 'SearchError' },
    ] as const)(
        'refuses a pointer $name',
        Effect.fnUntraced(function* ({ locator, tag }) {
            const source = InterfaceDescription.fromToolbar({ current: Effect.succeed(TOOLS[0]), select: () => Effect.void, canvas: { view: Effect.succeedNone, apply: () => Effect.die('unexpected drawing') } });
            assert.strictEqual((yield* Effect.flip(source.operate({ _tag: 'pointer', locator, input: { pointer: [20, 30], modifiers: [] } })))._tag, tag);
        }),
    );

    it.effect(
        'emits the pointer only when a host notice changed it',
        Effect.fnUntraced(function* () {
            const { source } = yield* toolbarSource([TOOLS[0], TOOLS[1], TOOLS[1], TOOLS[0]]);
            assertDefined(source.pointer);
            assert.deepStrictEqual(yield* Stream.runCollect(source.pointer), [
                { holding: HOLDING, tool: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
                { holding: HOLDING, tool: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
            ]);
        }),
    );

    it.effect(
        'logs each run of failed pointer reads once and emits the readings after it',
        Effect.fnUntraced(function* () {
            const unreadable = Result.fail(new Cause.UnknownError('unreadable', 'tool unreadable'));
            const closed = Result.fail(new Cause.UnknownError('document missing', 'document unreadable'));
            const read = yield* Ref.make<Result.Result<(typeof TOOLS)[number], Cause.UnknownError>>(unreadable);
            const { pointer } = InterfaceDescription.fromToolbar({
                current: read.pipe(Ref.get, Effect.flatMap(Effect.fromResult)),
                select: () => Effect.void,
                changes: Stream.mapEffect(Stream.make(closed, Result.succeed(TOOLS[1]), Result.succeed(TOOLS[1]), unreadable, closed, Result.succeed(TOOLS[2])), (next) => Ref.set(read, next)),
            });
            assertDefined(pointer);
            assert.deepStrictEqual(yield* Stream.runCollect(pointer), [
                { tool: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
                { tool: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
            ]);
            assert.strictEqual((yield* TestConsole.logLines).filter((line) => line === 'pointer read failed').length, 2);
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
            toolbar: ['hand', 'select', 'hand', 'unknown'],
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
        assert.deepStrictEqual(InterfaceDescription.applyTools(described, { tools: HashMap.make(['pen', { label: 'Static Pen', shortcut: { key: 'p', modifiers: [] } }]), toolbar: ['pen'] }), {
            containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice', value: { _tag: 'text', value: 'pen' }, options: [{ locator: PEN, label: 'Static Pen', shortcut: { key: 'p', modifiers: [] } }] }] }],
            pointer: { tool: 'Brush', shortcut: { key: 'p', modifiers: [] } },
        });
    });

    it('leaves a choice outside the toolbar as it was', () => {
        const described = InterfaceDescription.make({ containers: [{ locator: MENU, kind: 'menu', controls: [{ locator: FILE, kind: 'choice', options: [{ locator: Array.append(MENU, ['item', 'pen'] as const), label: 'pen' }] }] }] });
        assert.deepStrictEqual(InterfaceDescription.applyTools(described, { tools: HashMap.make(['pen', { label: 'Pencil' }]), toolbar: ['pen'] }), described);
    });
});

describe('InterfaceDescription.merge', () => {
    it.effect(
        'operates and describes a locator through the source holding its root',
        Effect.fnUntraced(function* () {
            const [panelCalls, menuCalls] = yield* Effect.all([Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([]), Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([])]);
            const merged = InterfaceDescription.merge(recordingSource(PANEL, 'panel', panelCalls), recordingSource(MENU, 'menuBar', menuCalls));
            yield* merged.operate({ _tag: 'press', locator: FILE });
            yield* merged.operate({ _tag: 'press', locator: PANEL, to: true });
            assert.deepStrictEqual(yield* Ref.get(menuCalls), [{ _tag: 'press', locator: FILE }]);
            assert.deepStrictEqual(yield* Ref.get(panelCalls), [{ _tag: 'press', locator: PANEL, to: true }]);
            assert.deepStrictEqual(yield* merged.describe({ within: FILE }), { containers: [{ locator: FILE, kind: 'menuBar', controls: [] }] });
        }),
    );

    it.effect(
        'refuses a root no source holds, naming those they hold',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([]);
            const merged = InterfaceDescription.merge(recordingSource(PANEL, 'panel', calls), recordingSource(MENU, 'menuBar', calls));
            assert.deepStrictEqual(yield* merged.roots, [PANEL, MENU]);
            assert.deepStrictEqual(stated(yield* Effect.flip(merged.operate({ _tag: 'press', locator: CHOICE }))), { subject: 'interface source root', reason: { _tag: 'Missing' }, query: Option.some(Formatter.format(TOOLBAR)), candidates: [Formatter.format(PANEL), Formatter.format(MENU)] });
            assert.deepStrictEqual(yield* Ref.get(calls), []);
        }),
    );

    it.effect(
        'lists containers in source order under the tool the last source states',
        Effect.fnUntraced(function* () {
            const source = (described: InterfaceDescription) => ({ roots: Effect.succeed(described.containers.map(Struct.get('locator'))), describe: () => Effect.succeed(described), operate: () => Effect.void });
            const panel = InterfaceDescription.make({ containers: [{ locator: PANEL, kind: 'panel', controls: [] }], pointer: { tool: 'Pen', help: 'Draw', holding: HOLDING } });
            const menu = InterfaceDescription.make({ containers: [{ locator: MENU, kind: 'menuBar', controls: [] }], pointer: { tool: 'Hand' } });
            assert.deepStrictEqual(yield* InterfaceDescription.merge(source(panel), source(menu)).describe({}), { containers: [...panel.containers, ...menu.containers], pointer: { tool: 'Hand', holding: HOLDING } });
        }),
    );

    it.effect.each([
        { failing: ['panel', 'menu'], expected: ['menu', 'panel'] },
        { failing: ['menu'], expected: ['menu'] },
    ] as const)(
        'reports every source that failed to describe: $expected',
        Effect.fnUntraced(function* ({ failing, expected }) {
            const source = (name: 'panel' | 'menu', root: typeof InterfaceDescription.LocatorPath.Type) => ({
                roots: Effect.succeed([root]),
                describe: () => (Array.contains(failing, name) ? Effect.fail(new Cause.UnknownError(name, name)) : Effect.succeed(InterfaceDescription.make({ containers: [] }))),
                operate: () => Effect.void,
            });
            const cause = yield* InterfaceDescription.merge(source('panel', PANEL), source('menu', MENU)).describe({}).pipe(Effect.sandbox, Effect.flip);
            assert.deepStrictEqual<readonly string[]>(
                Array.sort(
                    cause.reasons.filter(Cause.isFailReason).map(({ error }) => error.message),
                    Order.String,
                ),
                expected,
            );
        }),
    );

    it.effect(
        'keeps the pointer of one source when that of another fails',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([]);
            const left = { ...recordingSource(PANEL, 'panel', calls), pointer: Stream.fail('panel unreadable') };
            const right = { ...recordingSource(MENU, 'menuBar', calls), pointer: Stream.make({ tool: 'Pen' }, { tool: 'Hand' }) };
            assert.deepStrictEqual(yield* Stream.runCollect(InterfaceDescription.merge(left, right).pointer), [{ tool: 'Pen' }, { tool: 'Hand' }]);
        }),
    );
});

describe('InterfaceDescription.serve', () => {
    const served = InterfaceDescription.serve({ describe: () => Effect.fail(new Cause.TimeoutError('server offline')), operate: () => Effect.succeed({ _tag: 'source', member: 'draw', approximated: [] }), pointer: Stream.make({ tool: 'Pen', shortcut: { key: 'p', modifiers: [] } }) });

    it.effect(
        'sends a failure of the source as one a client decodes',
        Effect.fnUntraced(function* () {
            const client = yield* RpcTest.makeClient(InterfaceDescription.Rpcs).pipe(Effect.provide(served.handlers));
            const failure = yield* Effect.flip(client.describe({}));
            assertInstanceOf(failure, AutomationError.ForeignError);
            assert.strictEqual(failure.message, 'server offline');
        }),
    );

    it.effect(
        'returns the route an operation took',
        Effect.fnUntraced(function* () {
            const client = yield* RpcTest.makeClient(InterfaceDescription.Rpcs).pipe(Effect.provide(served.handlers));
            assert.deepStrictEqual(yield* client.operate({ _tag: 'press', locator: PEN }), { _tag: 'source', member: 'draw', approximated: [] });
        }),
    );

    it.effect(
        'pushes the pointer encoded, without its empty modifiers',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* Stream.runCollect(served.pointer), [{ name: 'pointer', target: Option.none(), detail: Option.some({ tool: 'Pen', shortcut: { key: 'p' } }) }]);
        }),
    );
});
