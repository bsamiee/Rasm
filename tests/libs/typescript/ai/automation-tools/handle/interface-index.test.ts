import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { act } from '@rasm/automation-tools/handlers/act';
import { inspect } from '@rasm/automation-tools/handlers/inspect';
import { Target } from '@rasm/automation-tools/target';
import { Action } from '@rasm/macos-automation/action';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { ServerHandle } from '@rasm/mcp/server';
import { Array, Effect, Match, Option, Predicate, Ref, Result } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const locator = (element: ReturnType<InterfaceIndex['recall']>[number]['element']) => ('locator' in element ? element.locator : undefined);
const resolved = (held: InterfaceIndex, at: number | string) => Effect.fromResult(held.resolve(at));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, entry, installation, instance, open, remembered, target } = SyntheticApplication;
const index = (elements: readonly InterfaceElement[], map = InterfaceMap.empty) => InterfaceIndex.unread(instance.instance, map, elements);
const mapOf = (containers: InterfaceMap['containers']) => new InterfaceMap({ application: InterfaceMap.empty.application, containers });
const gallery = index([container(1, 'main', { title: 'Canvas', children: [control(12, 'shown', { text: 'Live' })] })], mapOf({ closed: entry('Gallery', { past: remembered('Past') }) }));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(['Inspect', 'Act refresh'] as const)('%s reads only the known container', (operation) =>
    Effect.gen(function* () {
        const scopes = yield* Ref.make<readonly (typeof InterfaceTree.Scope.Type)[]>([]);
        const main = container(1, 'main', { title: 'Inbox', children: [] });
        const subject = control(3, 'subject', { text: 'Subject', kind: 'text' });
        const draft = container(2, 'draft', { title: 'New Message', children: [subject] });
        const { run } = yield* open({
            read: (scope) =>
                Ref.update(scopes, Array.append(scope)).pipe(
                    Effect.as(
                        Match.value(scope).pipe(
                            Match.when({ _tag: 'container', ref: draft.ref }, () => ({ sequence: 2, elements: [draft] })),
                            Match.tag('application', () => ({ sequence: 1, elements: [main, draft] })),
                            Match.orElse(() => ({ sequence: 1, elements: [] })),
                        ),
                    ),
                ),
            client: { act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'value' }))], state: instance.state, released: [] }) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(target.read());
        yield* Ref.set(scopes, []);
        yield* operation === 'Inspect' ? run(inspect({ in: draft.ref })) : run(act({ steps: [{ _tag: 'press', at: subject.ref, to: 'Hello' }] }));
        assert.deepStrictEqual(yield* Ref.get(scopes), [{ _tag: 'container', ref: draft.ref }]);
    }),
);

it.effect('resolves a path by ordered ancestry and rejects the same leaf without its disambiguating parent', () =>
    Effect.gen(function* () {
        const held = index([container(1, 'main', { title: 'Sketchbook', children: [control(2, 'file', { text: 'File:', children: [control(3, 'save', { text: 'Export' })] }), control(4, 'edit', { text: 'Edit', children: [control(5, 'another', { text: 'Export' })] })] })]);
        const chosen = yield* resolved(held, 'File > Export');
        assert.deepStrictEqual([chosen.live, locator(chosen.element), chosen.path], [true, 'save', Option.some('Sketchbook > File > Export')]);
        const error = yield* Effect.flip(resolved(held, 'Export'));
        assertTrue(Predicate.isTagged(error, 'SearchError'));
        assert.strictEqual(error.reason._tag, 'Ambiguous');
        assert.deepStrictEqual(new Set(error.candidates), new Set(['3 Sketchbook > File > Export', '5 Sketchbook > Edit > Export']));
    }),
);

it.effect('falls back to the owning container when resolving by a control section name', () =>
    Effect.gen(function* () {
        const held = index([container(1, 'main', { title: 'Canvas', children: [control(2, 'stroke', { text: 'Width', section: 'Stroke Options' })] })]);
        const chosen = yield* resolved(held, 'Canvas > Stroke Options');
        assert.deepStrictEqual([chosen.live, locator(chosen.element)], [true, 'main']);
    }),
);

it.effect('uses exact reference numbers and ranks the live search result before remembered matches', () =>
    Effect.gen(function* () {
        const held = index([container(1, 'main', { title: 'Canvas', children: [control(71, 'live', { text: 'Paint', kind: 'action' }), control(72, 'checkbox', { text: 'Paint', kind: 'toggle' })] })], mapOf({ inactive: entry('Gallery', { past: remembered('Paint') }) }));
        const chosen = yield* resolved(held, 72);
        assert.strictEqual(locator(chosen.element), 'checkbox');
        assert.deepStrictEqual(
            held.find({ query: 'Paint', kind: Option.some('action'), among: Option.none() }).map(({ live, element }) => [live, locator(element)]),
            [
                [true, 'live'],
                [false, 'past'],
            ],
        );
    }),
);

it.effect('keeps the second remembered control with an otherwise identical label path addressable by suffix', () =>
    Effect.gen(function* () {
        const held = index([], mapOf({ closed: entry('Gallery', { first: remembered('Paint'), second: remembered('Paint', { first: '2026-01-02T00:00:00Z' }) }) }));
        const first = yield* resolved(held, 'Gallery > Paint');
        const second = yield* resolved(held, 'Gallery > Paint #2');
        assert.deepStrictEqual([locator(first.element), locator(second.element), second.token], ['first', 'second', Option.some('Gallery > Paint #2')]);
    }),
);

it.effect('returns the ordered live opener chain for a remembered item behind two dialogs', () =>
    Effect.gen(function* () {
        const main = entry('Canvas', { preferences: remembered('Preferences') });
        const middle = entry('Preferences', { advanced: remembered('Advanced') }, { openers: [{ container: 'main', control: 'preferences' }] });
        const last = entry('Advanced', { palette: remembered('Palette') }, { openers: [{ container: 'middle', control: 'advanced' }] });
        const held = index([container(1, 'main', { title: 'Canvas', children: [control(11, 'preferences', { text: 'Preferences' })] })], mapOf({ main, middle, last }));
        const wanted = yield* resolved(held, 'Palette');
        const chain = yield* Effect.fromResult(held.openers(wanted));
        assert.deepStrictEqual(
            chain.map(({ element, live }) => [locator(element), live]),
            [
                ['preferences', true],
                ['advanced', false],
            ],
        );
    }),
);

it.effect('rejects a circular remembered opener chain with no live starting point', () =>
    Effect.gen(function* () {
        const held = index([], mapOf({ a: entry('A', { openB: remembered('Open B') }, { openers: [{ container: 'b', control: 'openA' }] }), b: entry('B', { openA: remembered('Open A') }, { openers: [{ container: 'a', control: 'openB' }] }) }));
        const wanted = yield* resolved(held, 'Open A');
        const refused = yield* held.openers(wanted).pipe(Effect.fromResult, Effect.flip);
        assertInstanceOf(refused, AutomationError);
        assert.strictEqual(refused.reason._tag, 'notOpen');
    }),
);

it.effect('refuses a remembered opener when its locator identifies multiple live controls', () =>
    Effect.gen(function* () {
        const held = index(
            [container(1, 'main', { title: 'Canvas', children: [control(11, 'open', { text: 'Tools' }), control(12, 'open', { text: 'More tools' })] })],
            mapOf({ main: entry('Canvas', { open: remembered('Tools') }), next: entry('Tools', { pencil: remembered('Pencil') }, { openers: [{ container: 'main', control: 'open' }] }) }),
        );
        const wanted = yield* resolved(held, 'Pencil');
        const error = yield* held.openers(wanted).pipe(Effect.fromResult, Effect.flip);
        assertTrue(Predicate.isTagged(error, 'SearchError'));
        assert.strictEqual(error.reason._tag, 'Ambiguous');
        assert.deepStrictEqual(new Set(error.candidates), new Set(['Canvas > Tools', 'Canvas > More tools']));
    }),
);

it.effect('keeps a newer container when an older application-wide read arrives later', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make({ sequence: 10, elements: [container(1, 'main', { title: 'Canvas', children: [control(21, 'new', { text: 'New' })] })] });
        const { run } = yield* open({ read: (scope) => (scope._tag === 'menus' ? Effect.succeed({ sequence: 0, elements: [] }) : Ref.get(reads)) });
        yield* run(target.read());
        yield* Ref.set(reads, { sequence: 4, elements: [container(1, 'main', { title: 'Canvas', children: [control(22, 'old', { text: 'Old' })] }), container(3, 'sidebar', { title: 'Layers', children: [] })] });
        const { value } = yield* run(target.read());
        assert.strictEqual(value.tree.sequence, 10);
        assert.deepStrictEqual(new Set(value.nodes.map(({ element }) => element.ref)), new Set([1, 21, 3]));
    }),
);

it.effect.each([
    { truncated: true, expected: [1, 2, 3] },
    { truncated: false, expected: [1, 3] },
])('retains an unseen reference only when a later container read is truncated ($truncated)', ({ truncated, expected }) =>
    Effect.gen(function* () {
        const reads = yield* Ref.make({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [control(2, 'lost', { text: 'Layer 1' }), control(3, 'visible', { text: 'Layer 2' })] })] });
        const { run } = yield* open({ read: (scope) => (scope._tag === 'menus' ? Effect.succeed({ sequence: 0, elements: [] }) : Ref.get(reads)) });
        yield* run(target.read());
        yield* Ref.set(reads, { sequence: 2, elements: [container(1, 'main', { title: 'Canvas', children: [control(3, 'visible', { text: 'Layer 2' })], truncated })] });
        const { value } = yield* run(target.read());
        assert.deepStrictEqual(new Set(value.nodes.map(({ element }) => element.ref)), new Set(expected));
    }),
);

it.effect('drops a container a whole read showed once a later whole read misses it, and keeps one only a read of its own ever reached', () =>
    Effect.gen(function* () {
        const main = container(1, 'main', { title: 'Canvas', children: [] });
        const layers = container(3, 'sidebar', { title: 'Layers', children: [] });
        const popover = container(5, 'popover', { title: 'Swatches', kind: 'popover', children: [control(6, 'blue', { text: 'Blue' })] });
        const reads = yield* Ref.make({ sequence: 1, elements: [main, layers] });
        const { run } = yield* open({ read: (scope) => (scope._tag === 'application' ? Ref.get(reads) : Effect.succeed(scope._tag === 'container' ? { sequence: 2, elements: [popover] } : { sequence: 0, elements: [] })) });
        yield* run(target.read());
        yield* run(target.read({ _tag: 'container', ref: popover.ref }));
        yield* Ref.set(reads, { sequence: 3, elements: [main] });
        const { value } = yield* run(target.read());
        assert.deepStrictEqual(new Set(value.nodes.map(({ element }) => element.ref)), new Set([1, 5, 6]));
    }),
);

it.effect('keeps a container a close older than its read names, and refuses its controls after a newer close', () =>
    Effect.gen(function* () {
        const { run } = yield* open({ read: () => Effect.succeed({ sequence: 8, elements: [container(1, 'main', { title: 'Canvas', children: [control(2, 'draw', { text: 'Draw' })] })] }) });
        const { value } = yield* run(target.read());
        const stale = value.close({ sequence: 5, ref: 1, facts: ['old'] });
        assert.deepStrictEqual(
            stale.nodes.map(({ element }) => element.ref),
            [1, 2],
        );
        const closed = stale.close({ sequence: 9, ref: 1, facts: ['closed', '2026-01-01'] });
        assert.deepStrictEqual(closed.nodes, []);
        const refused = yield* Effect.flip(resolved(closed, 2));
        assertInstanceOf(refused, AutomationError);
        assert.deepStrictEqual([refused.reason._tag, refused.values], ['notOpen', ['window Canvas 1', 'closed', '2026-01-01']]);
    }),
);

it.effect('follows a reference of a closed container to the same control once the container opens again', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make({ sequence: 8, elements: [container(1, 'main', { title: 'Canvas', children: [control(2, 'draw', { text: 'Draw' })] })] });
        const { run } = yield* open({ read: (scope) => (scope._tag === 'menus' ? Effect.succeed({ sequence: 8, elements: [] }) : Ref.get(reads)) });
        const { value } = yield* run(target.read());
        yield* run(ServerHandle.use((handle) => handle.set(InterfaceIndex.Last, Option.some(value.close({ sequence: 9, ref: 1, facts: ['closed'] })))));
        yield* Ref.set(reads, { sequence: 10, elements: [container(11, 'main', { title: 'Canvas', children: [control(12, 'draw', { text: 'Draw' })] })] });
        const reopened = yield* run(target.read());
        const { live, element } = yield* resolved(reopened.value, 2);
        assert.deepStrictEqual([live, 'ref' in element ? element.ref : undefined], [true, 12]);
    }),
);

it.effect('grafts a newly opened menu into the initiating window rather than duplicating it at the root', () =>
    Effect.gen(function* () {
        const main = container(1, 'main', { title: 'Canvas', children: [control(11, 'file', { text: 'File', opens: 20 })] });
        const menu = container(20, 'file-menu', { title: 'File menu', children: [control(21, 'export', { text: 'Export' })], kind: 'menu' });
        const { run } = yield* open({
            read: (scope) =>
                Match.value(scope._tag).pipe(
                    Match.when('application', () => ({ sequence: 1, elements: [main] })),
                    Match.when('menu', () => ({ sequence: 2, elements: [menu] })),
                    Match.orElse(() => ({ sequence: 1, elements: [] })),
                    Effect.succeed,
                ),
        });
        yield* run(target.read());
        yield* run(target.read({ _tag: 'menu', ref: 11 }));
        const { value } = yield* run(target.last());
        const held = yield* Effect.fromOption(value);
        assert.deepStrictEqual(
            held.tree.elements.map(({ ref }) => ref),
            [1],
        );
        const found = yield* resolved(held, 'Canvas > File menu > Export');
        assert.strictEqual(locator(found.element), 'export');
    }),
);

it.effect('fills incomplete collections with at most 200 rows and skips already-filled collections at the same sequence', () =>
    Effect.gen(function* () {
        const collection = control(10, 'layers', { text: 'Layers', kind: 'collection', total: 245, children: [control(11, 'one', { text: 'One', kind: 'row' })] });
        const page = container(1, 'main', { title: 'Canvas', children: [control(10, 'layers', { text: 'Layers', kind: 'collection', total: 245, children: [control(11, 'one', { text: 'One', kind: 'row' }), control(12, 'two', { text: 'Two', kind: 'row' })] })] });
        const requested = yield* Ref.make<readonly (typeof InterfaceTree.Scope.Type)[]>([]);
        const { run } = yield* open({
            read: (scope) =>
                Ref.update(requested, (held) => [...held, scope]).pipe(
                    Effect.as(
                        Match.value(scope._tag).pipe(
                            Match.when('application', () => ({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [collection] })] })),
                            Match.when('rows', () => ({ sequence: 2, elements: [page] })),
                            Match.orElse(() => ({ sequence: 1, elements: [] })),
                        ),
                    ),
                ),
        });
        yield* run(target.read());
        const first = yield* run(target.fill());
        assert.deepStrictEqual(first.value, [{ ref: 10, total: 245, read: Result.succeed(2) }]);
        const second = yield* run(target.fill());
        assert.deepStrictEqual(second.value, []);
        assert.deepStrictEqual(
            (yield* Ref.get(requested)).filter(({ _tag }) => _tag === 'rows'),
            [{ _tag: 'rows', ref: 10, from: 0, count: 200 }],
        );
    }),
);

it.effect('aims at a number no read printed as it stands, and refuses a label none carries', () =>
    Effect.gen(function* () {
        const { run } = yield* open({ read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: [] })] : [] }) });
        assert.deepStrictEqual((yield* run(target.aim(999))).value, Result.fail(999));
        const { value } = yield* run(Effect.flip(target.aim('Missing Control')));
        assertTrue(Predicate.isTagged(value, 'SearchError'));
    }),
);

it.effect('registers remembered controls in one batch and keeps shown references', () =>
    Effect.gen(function* () {
        const asked = yield* Ref.make<readonly (readonly string[])[]>([]);
        const { run } = yield* open({ client: { intern: ({ locators }) => Ref.update(asked, Array.append(locators)).pipe(Effect.as([88])) } });
        const [shown, past] = yield* Effect.all([resolved(gallery, 12), resolved(gallery, 'Gallery > Past')]);
        yield* run(ServerHandle.use((handle) => handle.set(InterfaceIndex.Last, Option.some(gallery))));
        assert.deepStrictEqual([(yield* run(target.intern([shown]))).value, yield* Ref.get(asked)], [[12], []]);
        assert.deepStrictEqual([(yield* run(target.intern([past, shown, past]))).value, yield* Ref.get(asked)], [[88, 12, 88], [['past']]]);
        const { value } = yield* run(ServerHandle.use((handle) => handle.get(InterfaceIndex.Last)));
        assert.deepStrictEqual(
            Option.map(value, (held) => held.resolve(88)),
            Option.some(Result.succeed(past)),
        );
    }),
);

it.effect('refuses a remembered control the server gives no reference', () =>
    Effect.gen(function* () {
        const { run } = yield* open({ client: { intern: () => Effect.succeed([]) } });
        const past = yield* resolved(gallery, 'Gallery > Past');
        const { value } = yield* run(Effect.flip(target.intern([past])));
        assertInstanceOf(value, AutomationToolsError);
        assert.deepStrictEqual([value.reason, value.subject], [{ _tag: 'NotInterned' }, 'Gallery > Past']);
    }),
);

it.effect('expands unread menu bar items and submenus along a label path without duplicating the opener title', () =>
    Effect.gen(function* () {
        const bar = container(1, 'menu-bar', { title: '', kind: 'menuBar', children: [control(10, 'file', { text: 'File', opensPopup: true }), control(11, 'format', { text: 'Format', opensPopup: true })] });
        const fileMenu = container(20, 'file-menu', { title: 'File', kind: 'menu', children: [control(21, 'new', { text: 'New' })] });
        const formatMenu = container(30, 'format-menu', { title: 'Format', kind: 'menu', children: [control(31, 'font', { text: 'Font', opens: 40 })] });
        const fontMenu = container(40, 'font-menu', { title: 'Font', kind: 'menu', children: [control(41, 'bold', { text: 'Bold' })] });
        const menus = new Map([
            [10, { sequence: 2, elements: [fileMenu] }],
            [11, { sequence: 3, elements: [formatMenu] }],
            [31, { sequence: 4, elements: [fontMenu] }],
        ]);
        const { run } = yield* open({
            read: (scope) =>
                Match.value(scope).pipe(
                    Match.tag('menus', () => ({ sequence: 1, elements: [bar] })),
                    Match.tag('menu', ({ ref }) => menus.get(ref) ?? { sequence: 1, elements: [] }),
                    Match.orElse(() => ({ sequence: 1, elements: [] })),
                    Effect.succeed,
                ),
        });
        yield* run(target.read());
        const created = yield* run(target.reach('File > New'));
        assert.deepStrictEqual([created.value.live, locator(created.value.element), created.value.path], [true, 'new', Option.some('File > New')]);
        const opener = yield* run(target.reach('File'));
        assert.deepStrictEqual([opener.value.live, opener.value.element._tag, locator(opener.value.element)], [true, 'control', 'file']);
        const bold = yield* run(target.reach('Format > Font > Bold'));
        assert.deepStrictEqual([bold.value.live, locator(bold.value.element), bold.value.path], [true, 'bold', Option.some('Format > Font > Bold')]);
        const recalled = index([], mapOf({ bar: entry('', { file: remembered('File') }), menu: entry('File', { new: remembered('New') }, { openers: [{ container: 'bar', control: 'file' }] }) }));
        const rememberedNew = yield* resolved(recalled, 'File > New');
        assert.deepStrictEqual([locator(rememberedNew.element), rememberedNew.path], ['new', Option.some('File > New')]);
    }),
);

it.effect('expands a menu bar opener even when an empty menu container already exists or a nested control shares its name', () =>
    Effect.gen(function* () {
        const main = container(1, 'main', { title: 'Canvas', children: [control(2, 'nested-file', { text: 'File', opens: 3 })] });
        const bar = container(10, 'menu-bar', { title: '', kind: 'menuBar', children: [control(11, 'file', { text: 'File', opens: 20, opensPopup: true }), container(20, 'file-menu', { title: 'File', kind: 'menu', children: [] })] });
        const populated = container(20, 'file-menu', { title: 'File', kind: 'menu', children: [control(21, 'new', { text: 'New' })] });
        const { run } = yield* open({
            read: (scope) =>
                Match.value(scope).pipe(
                    Match.tag('application', () => ({ sequence: 1, elements: [main] })),
                    Match.tag('menus', () => ({ sequence: 1, elements: [bar] })),
                    Match.when({ _tag: 'menu', ref: 11 }, () => ({ sequence: 2, elements: [populated] })),
                    Match.orElse(() => ({ sequence: 1, elements: [] })),
                    Effect.succeed,
                ),
        });
        yield* run(target.read());
        const created = yield* run(target.reach('File > New'));
        assert.deepStrictEqual([created.value.live, locator(created.value.element), created.value.path], [true, 'new', Option.some('File > New')]);
    }),
);
