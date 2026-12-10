import { assert, describe, it } from '@effect/vitest';
import type { Action } from '@rasm/macos-automation/action';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Element } from '@rasm/macos-automation/interface/element';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Effect, Formatter, HashMap, Number, Option, Order, Ref, Result, Schema, Stream, Struct } from 'effect';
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

const wire = Schema.encodeSync(InterfaceDescription.LocatorPath);
const treeFrom = Schema.decodeUnknownSync(Element.InterfaceTree);
const treeTo = Schema.encodeSync(Element.InterfaceTree);
const hosted = Effect.fnUntraced(function* (script: readonly (typeof TOOLS)[number][] = []) {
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
const part = (root: typeof InterfaceDescription.LocatorPath.Type, kind: InterfaceDescription['containers'][number]['kind'], operated: Ref.Ref<readonly (typeof InterfaceDescription.Operation.Type)[]>) => ({
    roots: Effect.succeed([root]),
    describe: ({ within }: { readonly within?: typeof InterfaceDescription.LocatorPath.Type }) => Effect.succeed(InterfaceDescription.make({ containers: [{ locator: within ?? root, kind, controls: [] }] })),
    operate: (operation: typeof InterfaceDescription.Operation.Type) => Ref.update(operated, Array.append(operation)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('LocatorPath and description schema', () => {
    it('decodes role and identifier path segments from the protocol JSON, in order', () => {
        const json = '[{"key":{"identifier":{"value":"tool"}},"role":"toolbar"},{"key":{"identifier":{"value":"pen"}},"role":"tool"}]';
        assert.deepStrictEqual(Schema.decodeSync(InterfaceDescription.LocatorPath)(json), PEN);
        assert.deepStrictEqual(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(wire(PEN)), [
            { key: { identifier: { value: 'tool' } }, role: 'toolbar' },
            { key: { identifier: { value: 'pen' } }, role: 'tool' },
        ]);
    });

    const root = { locator: TOOLBAR, kind: 'toolbar', controls: [] } as const;
    const choice = { locator: CHOICE, kind: 'choice' } as const;
    const pen = { locator: PEN, label: 'Pen' } as const;

    it.each([
        { name: 'container/container', containers: [root, { locator: structuredClone(TOOLBAR), kind: 'panel', controls: [] }] },
        { name: 'container/control', containers: [{ ...root, controls: [{ kind: 'action', locator: structuredClone(TOOLBAR) }] }] },
        { name: 'control/control', containers: [{ ...root, controls: [choice, { locator: structuredClone(CHOICE), kind: 'action' }] }] },
        { name: 'control/option', containers: [{ ...root, controls: [{ ...choice, options: [{ locator: structuredClone(CHOICE), label: 'Duplicate' }] }] }] },
        { name: 'option/option', containers: [{ ...root, controls: [{ ...choice, options: [pen, { locator: structuredClone(PEN), label: 'Pencil' }] }] }] },
    ] as const)('refuses a repeated $name locator', ({ containers }) => {
        assert.throws(() => {
            Schema.decodeSync(Schema.toType(InterfaceDescription))({ containers });
        }, /one locator per container, control, and option/u);
    });

    it.each([
        {
            name: 'parent listed after child',
            containers: [
                { locator: PANEL, parent: TOOLBAR, kind: 'panel', controls: [] },
                { locator: TOOLBAR, kind: 'toolbar', controls: [] },
            ],
        },
        { name: 'self parent', containers: [{ locator: TOOLBAR, parent: TOOLBAR, kind: 'toolbar', controls: [] }] },
    ] as const)('refuses $name', ({ containers }) => {
        assert.throws(() => {
            Schema.decodeSync(Schema.toType(InterfaceDescription))({ containers });
        }, /each container after its parent/u);
    });

    it.each([
        { name: 'right button', input: { pointer: [3, 5], button: 'right' } },
        { name: 'relative motion', input: { pointer: [3, 5], by: [3, 2] } },
        { name: 'unpaired edge', input: { pointer: [3, 5], edge: 'down' } },
        { name: 'repeated press', input: { pointer: [3, 5], count: 2 } },
    ] as const)('refuses $name for a described canvas', ({ input }) => {
        assert.throws(() => {
            Schema.decodeSync(InterfaceDescription.Operation)({ _tag: 'pointer', locator: wire(CANVAS), input });
        }, /left press or drag/u);
    });
});

describe('compose', () => {
    it.effect('replaces a uniquely matching nested toolbar, preserving its geometry, other containers, and tree order', () =>
        Effect.gen(function* () {
            const accessible = treeFrom({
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
            const allocations = HashMap.make([wire(TOOLBAR), 4_294_967_391], [wire(CHOICE), 4_294_967_406], [wire(PEN), 4_294_967_427], [wire(PANEL), 4_294_967_453]);
            const { model, routes } = yield* InterfaceDescription.compose(accessible, description, (requested) => Effect.forEach(requested, (locator) => allocations.pipe(HashMap.get(locator), Effect.fromOption)));
            assert.deepStrictEqual(treeTo(model), {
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
                                locator: wire(TOOLBAR),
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
                                    { _tag: 'control', ref: 4_294_967_406, locator: wire(CHOICE), kind: 'choice', opens: 4_294_967_453, children: [{ _tag: 'option', ref: 4_294_967_427, label: 'Pen', shortcut: { key: 'p' }, help: 'Draw' }] },
                                    { _tag: 'container', ref: 43, locator: 'menu', kind: 'menu' },
                                    { _tag: 'container', ref: 4_294_967_453, locator: wire(PANEL), kind: 'panel', title: 'Tool settings' },
                                ],
                            },
                        ],
                    },
                    { _tag: 'container', ref: 44, locator: 'dialog', kind: 'dialog' },
                ],
            });
            assert.deepStrictEqual(routes.pipe(HashMap.toEntries, Array.sort(Order.mapInput(Order.Number, (entry: readonly [number, unknown]) => entry[0]))), [
                [4_294_967_391, TOOLBAR],
                [4_294_967_406, CHOICE],
                [4_294_967_427, PEN],
                [4_294_967_453, PANEL],
            ]);
        }),
    );

    it.effect('keeps ambiguous native containers and attaches the described container at the root when its parent is absent', () =>
        Effect.gen(function* () {
            const accessible = treeFrom({
                sequence: 2,
                elements: [
                    { _tag: 'container', ref: 5, kind: 'toolbar', locator: 'top' },
                    { _tag: 'container', ref: 6, kind: 'toolbar', locator: 'side' },
                ],
            });
            const described = InterfaceDescription.make({
                containers: [
                    { locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice', opens: MENU }] },
                    { locator: PANEL, parent: MENU, kind: 'panel', controls: [] },
                ],
            });
            const allocation = HashMap.make([wire(TOOLBAR), 31], [wire(CHOICE), 37], [wire(PANEL), 49], [wire(MENU), 57]);
            const requested = yield* Ref.make<readonly string[]>([]);
            const { model, routes } = yield* InterfaceDescription.compose(accessible, described, (locators) => requested.pipe(Ref.set(locators), Effect.andThen(Effect.forEach(locators, (locator) => allocation.pipe(HashMap.get(locator), Effect.fromOption)))));
            assert.deepStrictEqual(treeTo(model), {
                sequence: 2,
                elements: [
                    { _tag: 'container', ref: 5, locator: 'top', kind: 'toolbar' },
                    { _tag: 'container', ref: 6, locator: 'side', kind: 'toolbar' },
                    { _tag: 'container', ref: 31, locator: wire(TOOLBAR), kind: 'toolbar', children: [{ _tag: 'control', ref: 37, locator: wire(CHOICE), kind: 'choice', opens: 57 }] },
                    { _tag: 'container', ref: 49, locator: wire(PANEL), kind: 'panel' },
                ],
            });
            assert.deepStrictEqual(HashMap.get(routes, 57), Option.some(MENU));
            assert.deepStrictEqual(Array.sort(yield* Ref.get(requested), Order.String), Array.sort([wire(TOOLBAR), wire(CHOICE), wire(PANEL), wire(MENU)], Order.String));
        }),
    );

    it.effect('keeps a native container when two descriptions compete for it', () =>
        Effect.gen(function* () {
            const tree = treeFrom({ sequence: 1, elements: [{ _tag: 'container', ref: 3, kind: 'panel', locator: 'native panel' }] });
            const other = [['panel', 'properties']] as const;
            const described = InterfaceDescription.make({
                containers: [
                    { locator: PANEL, kind: 'panel', controls: [] },
                    { locator: other, kind: 'panel', controls: [] },
                ],
            });
            const { model } = yield* InterfaceDescription.compose(tree, described, () => Effect.succeed([20, 30]));
            assert.deepStrictEqual(treeTo(model).elements, [
                { _tag: 'container', ref: 3, kind: 'panel', locator: 'native panel' },
                { _tag: 'container', ref: 20, kind: 'panel', locator: wire(PANEL) },
                { _tag: 'container', ref: 30, kind: 'panel', locator: wire(other) },
            ]);
        }),
    );

    it.effect.each([
        { name: 'new tool clears stale shortcut and help', pointer: { tool: 'Pen' }, expected: { tool: 'Pen', holding: HOLDING } },
        { name: 'holding update retains tool metadata', pointer: { holding: ['circle'] }, expected: { tool: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Choose shapes', holding: ['circle'] } },
        { name: 'no pointer update retains all metadata', pointer: undefined, expected: { tool: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Choose shapes', holding: HOLDING } },
    ] as const)('$name while keeping native cursor and dragging frame', ({ pointer, expected }) =>
        Effect.gen(function* () {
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
            const tree = Element.InterfaceTree.make({ sequence: 8, pointer: nativePointer });
            const description = InterfaceDescription.make({ containers: [], ...(pointer === undefined ? {} : { pointer }) });
            const { model } = yield* InterfaceDescription.compose(tree, description, () => Effect.succeed([]));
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

    it.effect('rejects an interner that omits a reference', () =>
        Effect.gen(function* () {
            const description = InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [{ locator: CHOICE, kind: 'choice' }] }] });
            const failed = yield* Effect.flip(InterfaceDescription.compose(Element.InterfaceTree.make({ sequence: 1 }), description, () => Effect.succeed([99])));
            assert.instanceOf(failed, Cause.NoSuchElementError);
            assert.match(failed.message, /1 references for 2 locators/u);
        }),
    );
});

describe('fromToolbar', () => {
    it.effect('labels the current option from the host reading, retaining other listed options and their metadata', () =>
        Effect.gen(function* () {
            const source = InterfaceDescription.fromToolbar({
                current: Effect.succeed({ id: 'pen', label: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] } }),
                listed: Effect.succeed(TOOLS),
                select: () => Effect.void,
                pointer: Effect.succeed({ holding: HOLDING }),
            });
            const described = yield* source.describe({ within: TOOLBAR });
            assert.deepStrictEqual(described, {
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
            assert.deepStrictEqual(yield* source.roots, [TOOLBAR]);
        }),
    );

    it.effect('refuses a description scoped to another root, naming its supported root', () =>
        Effect.gen(function* () {
            const { source } = yield* hosted();
            const failed = yield* Effect.flip(source.describe({ within: PANEL }));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(Struct.pick(failed, ['subject', 'reason', 'query', 'candidates']), { subject: 'toolbar container', reason: { _tag: 'Missing' }, query: Option.some(Formatter.format(PANEL)), candidates: [Formatter.format(TOOLBAR)] });
        }),
    );

    it.effect('chooses a listed tool by option locator or displayed label, and reports a different read-back as a refused selection', () =>
        Effect.gen(function* () {
            const { held, source } = yield* hosted();
            yield* source.operate({ _tag: 'press', locator: PEN });
            assert.strictEqual((yield* Ref.get(held)).id, 'pen');
            yield* source.operate({ _tag: 'press', locator: CHOICE, to: 'Selection' });
            assert.strictEqual((yield* Ref.get(held)).id, 'select');
            const failed = yield* Effect.flip(source.operate({ _tag: 'press', locator: HAND }));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(Struct.pick(failed, ['subject', 'reason', 'query', 'candidates']), { subject: 'active tool', reason: { _tag: 'Missing' }, query: Option.some('hand'), candidates: ['select', 'Selection'] });
            assert.strictEqual((yield* Ref.get(held)).id, 'select');
        }),
    );

    it.effect('uses the id in the choice when the host has no listing, and accepts that id to select a tool', () =>
        Effect.gen(function* () {
            const held = yield* Ref.make('pen');
            const source = InterfaceDescription.fromToolbar({
                current: held.pipe(
                    Ref.get,
                    Effect.map((id) => ({ id, label: 'Displayed tool' })),
                ),
                select: (id) => Ref.set(held, id),
            });
            const described = yield* source.describe({});
            assert.deepStrictEqual(described.containers[0]?.controls[0], { locator: CHOICE, label: { text: 'tool' }, kind: 'choice', selected: 'attribute', value: { _tag: 'text', value: 'pen' } });
            yield* Ref.set(held, 'select');
            yield* source.operate({ _tag: 'press', locator: CHOICE, to: 'pen' });
            assert.strictEqual(yield* Ref.get(held), 'pen');
        }),
    );

    it.effect('passes the active tool path to its option provider, and operates an option with the full relative path and value', () =>
        Effect.gen(function* () {
            const paths = yield* Ref.make<readonly (typeof InterfaceDescription.LocatorPath.Type)[]>([]);
            const calls = yield* Ref.make<readonly unknown[]>([]);
            const thickness = [...PEN, ['group', 'stroke'], ['number', 'thickness']] as const;
            const setting = { locator: thickness, kind: 'number', label: { text: 'Thickness' }, value: { _tag: 'integer', value: 3 } } as const;
            const source = InterfaceDescription.fromToolbar({
                current: Effect.succeed(TOOLS[1]),
                select: () => Effect.die('unexpected selection'),
                options: {
                    describe: (at) => paths.pipe(Ref.update(Array.append(at)), Effect.as([setting])),
                    operate: (tool, path, to) => Ref.update(calls, Array.append({ tool, path, to })),
                },
            });
            const described = yield* source.describe({});
            assert.deepStrictEqual(described.containers[0]?.controls[1], setting);
            assert.deepStrictEqual(yield* Ref.get(paths), [PEN]);
            yield* source.operate({ _tag: 'press', locator: thickness, to: 27 });
            assert.deepStrictEqual(yield* Ref.get(calls), [{ tool: 'pen', path: ['stroke', 'thickness'], to: 27 }]);
        }),
    );

    it.effect('does not operate an option for an inactive tool', () =>
        Effect.gen(function* () {
            const calls = yield* Ref.make(0);
            const source = InterfaceDescription.fromToolbar({ current: Effect.succeed(TOOLS[0]), select: () => Effect.die('unexpected selection'), options: { describe: () => Effect.succeed([]), operate: () => Ref.update(calls, Number.increment) } });
            const failed = yield* Effect.flip(source.operate({ _tag: 'press', locator: [...PEN, ['number', 'thickness']], to: 7 }));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(Struct.pick(failed, ['subject', 'reason', 'query', 'candidates']), { subject: 'current tool option', reason: { _tag: 'Missing' }, query: Option.some('pen'), candidates: ['select'] });
            assert.strictEqual(yield* Ref.get(calls), 0);
        }),
    );

    it.effect('transforms the canvas drag relative to the frame origin, carrying pressure, tilt and modifiers through', () =>
        Effect.gen(function* () {
            const calls = yield* Ref.make<readonly (typeof Action.PointerInput.Type)[]>([]);
            const frame = [
                [10, 20],
                [100, 60],
            ] as const;
            const source = InterfaceDescription.fromToolbar({
                current: Effect.succeed(TOOLS[0]),
                select: () => Effect.void,
                canvas: {
                    view: Effect.succeedSome({ frame, transform: [2, -1, 3, 4, 7, -9] }),
                    apply: (input) => calls.pipe(Ref.update(Array.append(input)), Effect.as({ member: 'draw', approximated: ['pressure'] })),
                },
            });
            const described = yield* source.describe({});
            assert.deepStrictEqual(described.containers[0]?.controls[1], { locator: CANVAS, kind: 'region', label: { text: 'canvas' }, frame });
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
            assert.deepStrictEqual(yield* Ref.get(calls), [
                {
                    pointer: [28, 8, 0.25, -0.5, 0.7],
                    path: [
                        [14, 4, 0.75, 0.1, -0.6],
                        [16, -19, 0.9, 0.2, -0.3],
                    ],
                    modifiers: ['shift'],
                },
            ]);
            assert.deepStrictEqual(route, { _tag: 'source', member: 'draw', approximated: ['pressure'] });
        }),
    );

    it.effect('hides the canvas without an active view and rejects a pointer operation there', () =>
        Effect.gen(function* () {
            const source = InterfaceDescription.fromToolbar({ current: Effect.succeed(TOOLS[0]), select: () => Effect.void, canvas: { view: Effect.succeedNone, apply: () => Effect.die('unexpected drawing') } });
            const described = yield* source.describe({});
            assert.deepStrictEqual(
                described.containers[0]?.controls.map(({ locator }) => locator),
                [CHOICE],
            );
            const failed = yield* Effect.flip(source.operate({ _tag: 'pointer', locator: CANVAS, input: { pointer: [20, 30], modifiers: [] } }));
            assert.instanceOf(failed, Cause.NoSuchElementError);
            assert.strictEqual(failed.message, 'no active document');
        }),
    );

    it.effect('emits a pointer update only when host notices reveal a new value', () =>
        Effect.gen(function* () {
            const { source } = yield* hosted([TOOLS[0], TOOLS[1], TOOLS[1], TOOLS[0]]);
            assert.isDefined(source.pointer);
            assert.deepStrictEqual(yield* Stream.runCollect(source.pointer), [
                { holding: HOLDING, tool: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
                { holding: HOLDING, tool: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
            ]);
        }),
    );

    it.effect('logs successive failed reads once per failure run, and resumes emitting distinct successful reads', () =>
        Effect.gen(function* () {
            const fail = Result.fail(new Cause.UnknownError('unreadable', 'tool unreadable'));
            const another = Result.fail(new Cause.UnknownError('document missing', 'document unreadable'));
            const pen = Result.succeed(TOOLS[1]);
            const hand = Result.succeed(TOOLS[2]);
            const read = yield* Ref.make<Result.Result<(typeof TOOLS)[number], Cause.UnknownError>>(fail);
            const source = InterfaceDescription.fromToolbar({ current: read.pipe(Ref.get, Effect.flatMap(Effect.fromResult)), select: () => Effect.void, changes: Stream.mapEffect(Stream.fromIterable([another, pen, pen, fail, another, hand]), (next) => Ref.set(read, next)) });
            assert.isDefined(source.pointer);
            assert.deepStrictEqual(yield* Stream.runCollect(source.pointer), [
                { tool: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
                { tool: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
            ]);
            assert.deepStrictEqual(
                (yield* TestConsole.logLines).filter((line) => line === 'pointer read failed'),
                ['pointer read failed', 'pointer read failed'],
            );
        }),
    );
});

describe('applyTools', () => {
    it.effect('enriches id-only labels and missing fields without replacing live metadata, adding ordered toolbar entries once', () =>
        Effect.gen(function* () {
            const source = InterfaceDescription.fromToolbar({
                current: Effect.succeed({ id: 'pen', label: 'pen', help: 'Live hint' }),
                listed: Effect.succeed([
                    { id: 'select', label: 'Selection (live)', shortcut: { key: 's', modifiers: ['option'] } },
                    { id: 'pen', label: 'pen' },
                ]),
                select: () => Effect.void,
                pointer: Effect.succeed({ holding: HOLDING }),
            });
            const description = yield* source.describe({});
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
                                    { locator: PEN, label: 'Pencil', shortcut: { key: 'b', modifiers: ['shift'] }, help: 'Live hint' },
                                    { locator: HAND, label: 'Hand' },
                                    { locator: Array.append(TOOLBAR, ['tool', 'unknown'] as const), label: 'unknown' },
                                ],
                            },
                        ],
                    },
                ],
                pointer: { tool: 'Pencil', shortcut: { key: 'b', modifiers: ['shift'] }, help: 'Live hint', holding: HOLDING },
            });
        }),
    );

    it.effect('fills metadata without changing the selection id for an unlisted current tool', () =>
        Effect.gen(function* () {
            const description = yield* InterfaceDescription.fromToolbar({ current: Effect.succeed({ id: 'pen', label: 'Brush' }), select: () => Effect.void }).describe({});
            const decorated = InterfaceDescription.applyTools(description, { tools: HashMap.make(['pen', { label: 'Static Pen', shortcut: { key: 'p', modifiers: [] } }]), toolbar: ['pen'] });
            assert.deepStrictEqual(decorated.containers[0]?.controls[0], { locator: CHOICE, label: { text: 'tool' }, kind: 'choice', selected: 'attribute', value: { _tag: 'text', value: 'pen' }, options: [{ locator: PEN, label: 'Static Pen', shortcut: { key: 'p', modifiers: [] } }] });
            assert.deepStrictEqual(decorated.pointer, { tool: 'Brush', shortcut: { key: 'p', modifiers: [] } });
        }),
    );

    it('does not change a choice outside the toolbar', () => {
        const description = InterfaceDescription.make({
            containers: [
                {
                    locator: MENU,
                    kind: 'menu',
                    controls: [
                        {
                            locator: FILE,
                            kind: 'choice',
                            options: [{ locator: Array.append(MENU, ['item', 'pen'] as const), label: 'pen' }],
                        },
                    ],
                },
            ],
        });
        assert.deepStrictEqual(InterfaceDescription.applyTools(description, { tools: HashMap.make(['pen', { label: 'Pencil' }]), toolbar: ['pen'] }), description);
    });
});

describe('merge', () => {
    it.effect('routes each operation and scoped description to the owning source, naming available roots on rejection', () =>
        Effect.gen(function* () {
            const [panelCalls, menuCalls] = yield* Effect.all([Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([]), Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([])]);
            const merged = InterfaceDescription.merge(part(PANEL, 'panel', panelCalls), part(MENU, 'menuBar', menuCalls));
            const menu = { _tag: 'press', locator: FILE } as const;
            const panel = { _tag: 'press', locator: PANEL, to: true } as const;
            yield* merged.operate(menu);
            yield* merged.operate(panel);
            assert.deepStrictEqual([yield* Ref.get(menuCalls), yield* Ref.get(panelCalls)], [[menu], [panel]]);
            assert.deepStrictEqual(yield* merged.roots, [PANEL, MENU]);
            assert.deepStrictEqual(yield* merged.describe({ within: FILE }), { containers: [{ locator: FILE, kind: 'menuBar', controls: [] }] });
            const failed = yield* Effect.flip(merged.operate({ _tag: 'press', locator: CHOICE }));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(Struct.pick(failed, ['reason', 'subject', 'query', 'candidates']), { reason: { _tag: 'Missing' }, subject: 'interface source root', query: Option.some(Formatter.format(TOOLBAR)), candidates: [Formatter.format(PANEL), Formatter.format(MENU)] });
            assert.deepStrictEqual([yield* Ref.get(menuCalls), yield* Ref.get(panelCalls)], [[menu], [panel]]);
        }),
    );

    it.effect('combines containers in source order and clears old tool’s metadata when a later source states a new tool', () =>
        Effect.gen(function* () {
            const first = InterfaceDescription.make({ containers: [{ locator: PANEL, kind: 'panel', controls: [] }], pointer: { tool: 'Pen', help: 'Draw', holding: HOLDING } });
            const second = InterfaceDescription.make({ containers: [{ locator: MENU, kind: 'menuBar', controls: [] }], pointer: { tool: 'Hand' } });
            assert.deepStrictEqual(yield* InterfaceDescription.merge({ roots: Effect.succeed([PANEL]), describe: () => Effect.succeed(first), operate: () => Effect.void }, { roots: Effect.succeed([MENU]), describe: () => Effect.succeed(second), operate: () => Effect.void }).describe({}), {
                containers: [
                    { locator: PANEL, kind: 'panel', controls: [] },
                    { locator: MENU, kind: 'menuBar', controls: [] },
                ],
                pointer: { tool: 'Hand', holding: HOLDING },
            });
        }),
    );

    it.effect.each([
        { failing: ['panel', 'menu'], expected: ['menu', 'panel'] },
        { failing: ['menu'], expected: ['menu'] },
    ] as const)('returns every source failure without concealing partial failure: $expected', ({ failing, expected }) =>
        Effect.gen(function* () {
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

    it.effect('keeps pointer events from one source when another fails', () =>
        Effect.gen(function* () {
            const calls = yield* Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([]);
            const left = { ...part(PANEL, 'panel', calls), pointer: Stream.fail('panel unreadable') };
            const right = { ...part(MENU, 'menuBar', calls), pointer: Stream.make({ tool: 'Pen' }, { tool: 'Hand' }) };
            assert.deepStrictEqual(yield* Stream.runCollect(InterfaceDescription.merge(left, right).pointer), [{ tool: 'Pen' }, { tool: 'Hand' }]);
        }),
    );
});

describe('serve', () => {
    it.effect('serves description and operation handlers through the public RPC group and forwards encoded pointer events', () =>
        Effect.gen(function* () {
            const description = InterfaceDescription.make({ containers: [{ locator: PANEL, kind: 'panel', controls: [] }] });
            const calls = yield* Ref.make<readonly unknown[]>([]);
            const denied = AutomationError.of({ _tag: 'Absent' }, 'tool option');
            const service = InterfaceDescription.serve({
                describe: (payload) => calls.pipe(Ref.update(Array.append(payload)), Effect.as(description)),
                operate: (payload) => calls.pipe(Ref.update(Array.append(payload)), Effect.andThen(payload._tag === 'press' ? Effect.fail(denied) : Effect.succeed({ _tag: 'source' as const, member: 'draw', approximated: ['pressure'] }))),
                pointer: Stream.make({ tool: 'Pen', shortcut: { key: 'p', modifiers: [] }, holding: HOLDING }),
            });
            const client = yield* RpcTest.makeClient(InterfaceDescription.Rpcs).pipe(Effect.provide(service.handlers));
            const operation = { _tag: 'press', locator: FILE, to: 'Sample' } as const;
            assert.deepStrictEqual(yield* client.describe({ within: PANEL }), description);
            const sample = { _tag: 'pointer', locator: CANVAS, input: { pointer: [3, 8], modifiers: [] } } as const;
            assert.deepStrictEqual(yield* client.operate(sample), { _tag: 'source', member: 'draw', approximated: ['pressure'] });
            assert.deepStrictEqual(yield* Effect.flip(client.operate(operation)), denied);
            assert.deepStrictEqual(yield* Ref.get(calls), [{ within: PANEL }, sample, operation]);
            assert.deepStrictEqual(yield* Stream.runCollect(service.pointer), [{ name: 'pointer', target: Option.none(), detail: Option.some({ tool: 'Pen', shortcut: { key: 'p' }, holding: HOLDING }) }]);
        }),
    );

    it.effect('emits no pointer event when a source does not expose pointer updates', () =>
        Effect.gen(function* () {
            const served = InterfaceDescription.serve({ describe: () => Effect.succeed(InterfaceDescription.make({ containers: [] })), operate: () => Effect.void });
            assert.deepStrictEqual(yield* Stream.runCollect(served.pointer), []);
        }),
    );
});
