import { assert, it } from '@effect/vitest';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import type { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Effect, Function, Match, Option, Ref, Result, Schema } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, fixture, index, live, row, tree } = Fixtures;

// --- [OPERATIONS] ----------------------------------------------------------------------

const locator = (element: Parameters<typeof InterfaceIndex.open>[1]['element']) => ('locator' in element ? element.locator : undefined);
const resolved = (held: InterfaceIndex, at: number | string) => Effect.fromResult(InterfaceIndex.resolve(held, at));
const stats = (first = '2026-01-01T00:00:00Z') => ({ seen: 1, missed: 0, first, last: first, revision: first, persistent: true, unexplained: [] });
const entry = (title: string, controls: Readonly<Record<string, unknown>>, openers: readonly { readonly container: string; readonly control: string }[] = []) =>
    Schema.decodeUnknownSync(InterfaceMap.Entry)({ container: { title, kind: 'window', modal: false, scopes: [], stats: stats(), openers: openers.map((opener) => ({ ...opener, stats: stats() })) }, controls });
const remembered = (text: string, first?: string) => ({ kind: 'action', role: 'AXButton', positional: false, label: { text }, stats: stats(first) });
const mapOf = (containers: InterfaceMap['containers']) => new InterfaceMap({ application: InterfaceMap.empty.application, containers });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('resolves a path by ordered ancestry and rejects the same leaf without its disambiguating parent', () =>
    Effect.gen(function* () {
        const held = index([container(1, 'main', { title: 'Sketchbook', children: [control(2, 'file', { text: 'File:', children: [control(3, 'save', { text: 'Export' })] }), control(4, 'edit', { text: 'Edit', children: [control(5, 'another', { text: 'Export' })] })] })]);
        const chosen = yield* resolved(held, 'File > Export');
        assert.deepStrictEqual([chosen.live, locator(chosen.element), chosen.path], [true, 'save', Option.some('Sketchbook > File > Export')]);
        const error = yield* Effect.flip(resolved(held, 'Export'));
        assert.strictEqual(error.reason._tag, 'Ambiguous');
        assert.deepStrictEqual('candidates' in error ? new Set(error.candidates) : undefined, new Set(['3 Sketchbook > File > Export', '5 Sketchbook > Edit > Export']));
    }),
);

it.effect('uses exact reference numbers and ranks the live search result before remembered matches', () =>
    Effect.gen(function* () {
        const held = index([container(1, 'main', { title: 'Canvas', children: [control(71, 'live', { text: 'Paint', kind: 'action' }), control(72, 'checkbox', { text: 'Paint', kind: 'toggle' })] })], mapOf({ inactive: entry('Gallery', { past: remembered('Paint') }) }));
        const chosen = yield* resolved(held, 72);
        assert.strictEqual(locator(chosen.element), 'checkbox');
        assert.deepStrictEqual(
            InterfaceIndex.find(held, { query: 'Paint', kind: Option.some('action'), among: Option.none() }).map(({ live: shown, element }) => [shown, locator(element)]),
            [
                [true, 'live'],
                [false, 'past'],
            ],
        );
    }),
);

it.effect('keeps the second remembered control with an otherwise identical label path addressable by suffix', () =>
    Effect.gen(function* () {
        const held = index([], mapOf({ closed: entry('Gallery', { first: remembered('Paint'), second: remembered('Paint', '2026-01-02T00:00:00Z') }) }));
        const first = yield* resolved(held, 'Gallery > Paint');
        const second = yield* resolved(held, 'Gallery > Paint #2');
        assert.deepStrictEqual([locator(first.element), locator(second.element), second.token], ['first', 'second', Option.some('Gallery > Paint #2')]);
    }),
);

it.effect('returns the ordered live opener chain for a remembered item behind two dialogs', () =>
    Effect.gen(function* () {
        const main = entry('Canvas', { preferences: remembered('Preferences') });
        const middle = entry('Preferences', { advanced: remembered('Advanced') }, [{ container: 'main', control: 'preferences' }]);
        const last = entry('Advanced', { palette: remembered('Palette') }, [{ container: 'middle', control: 'advanced' }]);
        const held = index([container(1, 'main', { title: 'Canvas', children: [control(11, 'preferences', { text: 'Preferences' })] })], mapOf({ main, middle, last }));
        const wanted = yield* resolved(held, 'Palette');
        const chain = yield* Effect.fromResult(InterfaceIndex.open(held, wanted));
        assert.deepStrictEqual(
            chain.map(({ element, live: shown }) => [locator(element), shown]),
            [
                ['preferences', true],
                ['advanced', false],
            ],
        );
    }),
);

it.effect('rejects a circular remembered opener chain with no live starting point', () =>
    Effect.gen(function* () {
        const held = index([], mapOf({ a: entry('A', { openB: remembered('Open B') }, [{ container: 'b', control: 'openA' }]), b: entry('B', { openA: remembered('Open A') }, [{ container: 'a', control: 'openB' }]) }));
        const wanted = yield* resolved(held, 'Open A');
        const refused = yield* InterfaceIndex.open(held, wanted).pipe(Effect.fromResult, Effect.flip);
        assert.strictEqual(refused.reason._tag, 'NotOpen');
    }),
);

it.effect('refuses a remembered opener when its locator identifies multiple live controls', () =>
    Effect.gen(function* () {
        const held = index(
            [container(1, 'main', { title: 'Canvas', children: [control(11, 'open', { text: 'Tools' }), control(12, 'open', { text: 'More tools' })] })],
            mapOf({ main: entry('Canvas', { open: remembered('Tools') }), next: entry('Tools', { pencil: remembered('Pencil') }, [{ container: 'main', control: 'open' }]) }),
        );
        const wanted = yield* resolved(held, 'Pencil');
        const error = yield* InterfaceIndex.open(held, wanted).pipe(Effect.fromResult, Effect.flip);
        assert.strictEqual(error.reason._tag, 'Ambiguous');
        assert.deepStrictEqual('candidates' in error ? new Set(error.candidates) : undefined, new Set(['Canvas > Tools', 'Canvas > More tools']));
    }),
);

it.effect('keeps a newer container when an older application-wide read arrives later', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make(tree(10, [container(1, 'main', { title: 'Canvas', children: [control(21, 'new', { text: 'New' })] })]));
        const { run } = yield* fixture({ read: (scope) => (scope._tag === 'menus' ? Effect.succeed(tree(0, [])) : Ref.get(reads)) });
        const target = { row, live };
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, tree(4, [container(1, 'main', { title: 'Canvas', children: [control(22, 'old', { text: 'Old' })] }), container(3, 'sidebar', { title: 'Layers', children: [] })]));
        const { value } = yield* run(InterfaceIndex.read(target));
        assert.strictEqual(value.tree.sequence, 10);
        assert.deepStrictEqual(new Set(InterfaceIndex.list(value).map(({ element }) => element.ref)), new Set([1, 21, 3]));
    }),
);

it.effect.each([
    { truncated: true, expected: [1, 2, 3] },
    { truncated: false, expected: [1, 3] },
])('retains an unseen reference only when a later container read is truncated ($truncated)', ({ truncated, expected }) =>
    Effect.gen(function* () {
        const reads = yield* Ref.make(tree(1, [container(1, 'main', { title: 'Canvas', children: [control(2, 'lost', { text: 'Layer 1' }), control(3, 'visible', { text: 'Layer 2' })] })]));
        const { run } = yield* fixture({ read: (scope) => (scope._tag === 'menus' ? Effect.succeed(tree(0, [])) : Ref.get(reads)) });
        const target = { row, live };
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, tree(2, [container(1, 'main', { title: 'Canvas', children: [control(3, 'visible', { text: 'Layer 2' })], truncated })]));
        const { value } = yield* run(InterfaceIndex.read(target));
        assert.deepStrictEqual(new Set(InterfaceIndex.list(value).map(({ element }) => element.ref)), new Set(expected));
    }),
);

it.effect('a delayed close cannot erase a later read, but a newer close loses that container and its children', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture({ read: (scope) => Effect.succeed(tree(8, scope._tag === 'menus' ? [] : [container(1, 'main', { title: 'Canvas', children: [control(2, 'draw', { text: 'Draw' })] })])) });
        const { value } = yield* run(InterfaceIndex.read({ row, live }));
        const stale = InterfaceIndex.close(value, { sequence: 5, ref: 1, facts: ['old'] });
        assert.deepStrictEqual(
            InterfaceIndex.list(stale).map(({ element }) => element.ref),
            [1, 2],
        );
        const closed = InterfaceIndex.close(stale, { sequence: 9, ref: 1, facts: ['closed', '2026-01-01'] });
        const error = yield* Effect.flip(resolved(closed, 2));
        assert.strictEqual(error.reason._tag, 'NotOpen');
        assert.deepStrictEqual('values' in error ? error.values : undefined, ['window Canvas 1', 'closed', '2026-01-01']);
    }),
);

it.effect('grafts a newly opened menu into the initiating window rather than duplicating it at the root', () =>
    Effect.gen(function* () {
        const main = container(1, 'main', { title: 'Canvas', children: [control(11, 'file', { text: 'File', opens: 20 })] });
        const menu = container(20, 'file-menu', { title: 'File menu', children: [control(21, 'export', { text: 'Export' })], kind: 'menu' });
        const { run } = yield* fixture({
            read: (scope) =>
                Match.value(scope._tag).pipe(
                    Match.when('application', () => tree(1, [main])),
                    Match.when('menu', () => tree(2, [menu])),
                    Match.orElse(() => tree(1, [])),
                    Effect.succeed,
                ),
        });
        yield* run(InterfaceIndex.read({ row, live }));
        yield* run(InterfaceIndex.read({ row, live }, { _tag: 'menu', ref: 11 }));
        const { value } = yield* run(InterfaceIndex.lastOf(live.instance));
        const held = yield* Effect.fromOption(value);
        assert.deepStrictEqual(
            held.tree.elements.map(({ ref }) => ref),
            [1],
        );
        const found = yield* resolved(held, 'Canvas > File menu > Export');
        assert.deepStrictEqual(locator(found.element), 'export');
    }),
);

it.effect('fills incomplete collections with at most 200 rows and reports the actual fetched count', () =>
    Effect.gen(function* () {
        const collection = control(10, 'layers', { text: 'Layers', kind: 'collection', total: 245, children: [control(11, 'one', { text: 'One', kind: 'row' })] });
        const page = container(1, 'main', { title: 'Canvas', children: [control(10, 'layers', { text: 'Layers', kind: 'collection', total: 245, children: [control(11, 'one', { text: 'One', kind: 'row' }), control(12, 'two', { text: 'Two', kind: 'row' })] })] });
        const requested = yield* Ref.make<readonly (typeof Element.ReadScope.Type)[]>([]);
        const { run } = yield* fixture({
            read: (scope) =>
                Ref.update(requested, (held) => [...held, scope]).pipe(
                    Effect.as(
                        Match.value(scope._tag).pipe(
                            Match.when('application', () => tree(1, [container(1, 'main', { title: 'Canvas', children: [collection] })])),
                            Match.when('rows', () => tree(2, [page])),
                            Match.orElse(() => tree(1, [])),
                        ),
                    ),
                ),
        });
        const target = { row, live };
        yield* run(InterfaceIndex.read(target));
        const { value } = yield* Function.pipe(target, InterfaceIndex.fill, run);
        assert.deepStrictEqual(value, [{ ref: 10, total: 245, read: Result.succeed(2) }]);
        assert.deepStrictEqual(
            (yield* Ref.get(requested)).filter(({ _tag }) => _tag === 'rows'),
            [{ _tag: 'rows', ref: 10, from: 0, count: 200 }],
        );
    }),
);

it.effect('expands unread menu bar items and submenus along a label path without duplicating the opener title', () =>
    Effect.gen(function* () {
        const bar = container(1, 'menu-bar', { title: '', kind: 'menuBar', children: [control(10, 'file', { text: 'File', opensPopup: true }), control(11, 'format', { text: 'Format', opensPopup: true })] });
        const fileMenu = container(20, 'file-menu', { title: 'File', kind: 'menu', children: [control(21, 'new', { text: 'New' })] });
        const formatMenu = container(30, 'format-menu', { title: 'Format', kind: 'menu', children: [control(31, 'font', { text: 'Font', opens: 40 })] });
        const fontMenu = container(40, 'font-menu', { title: 'Font', kind: 'menu', children: [control(41, 'bold', { text: 'Bold' })] });
        const menus = new Map([
            [10, tree(2, [fileMenu])],
            [11, tree(3, [formatMenu])],
            [31, tree(4, [fontMenu])],
        ]);
        const { run } = yield* fixture({
            read: (scope) =>
                Match.value(scope).pipe(
                    Match.tag('menus', () => tree(1, [bar])),
                    Match.tag('menu', ({ ref }) => menus.get(ref) ?? tree(1, [])),
                    Match.orElse(() => tree(1, [])),
                    Effect.succeed,
                ),
        });
        const target = { row, live };
        yield* run(InterfaceIndex.read(target));
        const created = yield* run(InterfaceIndex.reach(target, 'File > New'));
        assert.deepStrictEqual([created.value.live, locator(created.value.element), created.value.path], [true, 'new', Option.some('File > New')]);
        const opener = yield* run(InterfaceIndex.reach(target, 'File'));
        assert.deepStrictEqual([opener.value.live, opener.value.element._tag, locator(opener.value.element)], [true, 'control', 'file']);
        const bold = yield* run(InterfaceIndex.reach(target, 'Format > Font > Bold'));
        assert.deepStrictEqual([bold.value.live, locator(bold.value.element), bold.value.path], [true, 'bold', Option.some('Format > Font > Bold')]);
        const recalled = index([], mapOf({ bar: entry('', { file: remembered('File') }), menu: entry('File', { new: remembered('New') }, [{ container: 'bar', control: 'file' }]) }));
        const rememberedNew = yield* resolved(recalled, 'File > New');
        assert.deepStrictEqual([locator(rememberedNew.element), rememberedNew.path], ['new', Option.some('File > New')]);
    }),
);
