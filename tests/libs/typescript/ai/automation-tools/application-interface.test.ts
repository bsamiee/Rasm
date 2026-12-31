import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { Target } from '@rasm/automation-tools/target';
import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { Array, Deferred, Effect, Fiber, Function, HashMap, Match, Option, Predicate, Ref, Result, Struct } from 'effect';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const locator = (element: Parameters<InterfaceOutline['openers']>[0]['element']) => ('locator' in element ? element.locator : undefined);
const resolved = (outline: InterfaceOutline, address: number | string) => Effect.fromResult(outline.resolve(address));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, entry, instance, open, storedControl, target, window } = FakeApplication;

const index = (elements: readonly InterfaceElement[], map = InterfaceMap.empty) => InterfaceOutline.make({ instance: instance.instance, tree: { sequence: 0, elements }, map });
const mapOf = (containers: InterfaceMap['containers']) => new InterfaceMap({ application: InterfaceMap.empty.application, containers });
const onTarget = <A, E, R>(use: (current: ApplicationInterface) => Effect.Effect<A, E, R>) => Effect.scoped(Effect.flatMap(Target.use(Struct.get('current')), use));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [READS]

it.effect.each(['Inspect', 'Act refresh'] as const)('%s reads only the known container', (operation) =>
    Effect.gen(function* () {
        const scopes = yield* Ref.make<readonly (typeof InterfaceTree.Scope.Type)[]>([]);
        const main = container(1, 'main', { title: 'Inbox', children: [] });
        const subject = control(3, 'subject', { text: 'Subject', kind: 'text' });
        const draft = container(2, 'draft', { title: 'New Message', children: [subject] });
        const { call } = yield* open({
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
        yield* call('applications', { action: 'open', application: instance.instance });
        yield* operation === 'Inspect' ? call('inspect', { in: draft.ref }) : call('act', { steps: [{ at: subject.ref, to: 'Hello' }] });
        assert.deepStrictEqual(yield* Ref.get(scopes), [{ _tag: 'application' }, { _tag: 'container', ref: draft.ref }]);
    }),
);

it.effect('keeps a newer container when an older application-wide read arrives later', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make({ sequence: 10, elements: [container(1, 'main', { title: 'Canvas', children: [control(21, 'new', { text: 'New' })] })] });
        const { run } = yield* open({ read: () => Ref.get(reads) });
        yield* run(target((selected) => selected.read()));
        yield* Ref.set(reads, { sequence: 4, elements: [container(1, 'main', { title: 'Canvas', children: [control(22, 'old', { text: 'Old' })] }), container(3, 'sidebar', { title: 'Layers', children: [] })] });
        const { value } = yield* run(onTarget((selected) => selected.read()));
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
        const { run } = yield* open({ read: () => Ref.get(reads) });
        yield* run(target((selected) => selected.read()));
        yield* Ref.set(reads, { sequence: 2, elements: [container(1, 'main', { title: 'Canvas', children: [control(3, 'visible', { text: 'Layer 2' })], truncated })] });
        const { value } = yield* run(onTarget((selected) => selected.read()));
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
        yield* run(target((selected) => selected.read()));
        yield* run(onTarget((selected) => selected.read({ _tag: 'container', ref: popover.ref })));
        yield* Ref.set(reads, { sequence: 3, elements: [main] });
        const { value } = yield* run(onTarget((selected) => selected.read()));
        assert.deepStrictEqual(new Set(value.nodes.map(({ element }) => element.ref)), new Set([1, 5, 6]));
    }),
);

it.effect('fails a read its session outlived, and keeps the interface the next session read', () =>
    Effect.gen(function* () {
        const replacement = Instance.Watched.make(Struct.assign(instance, { referenceScope: '00000000-0000-4000-8000-000000000043' }));
        const [entered, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const outlived = Effect.as(Effect.andThen(Deferred.succeed(entered, undefined), Deferred.await(release)), { sequence: 90, elements: [container(1, 'main', { title: 'Canvas', children: [] })] });
        const session = yield* Ref.make({ watched: instance, read: outlived });
        const { run, list } = yield* open({ read: () => Effect.flatMap(Ref.get(session), Struct.get('read')), client: { watch: () => Effect.map(Ref.get(session), Struct.get('watched')) } });
        yield* run(target(Effect.succeed));
        const late = yield* Effect.forkChild(run(onTarget((current) => Effect.flip(current.read()))));
        yield* Deferred.await(entered);
        yield* Ref.set(session, { watched: replacement, read: Effect.succeed({ sequence: 1, elements: [container(1, 'other', { title: 'Library', children: [] })] }) });
        yield* list([replacement]);
        yield* run(onTarget((current) => current.read()));
        yield* Deferred.succeed(release, undefined);
        const { value } = yield* Fiber.join(late);
        assertTrue(AutomationError.hasReason('ended')(value));
        const { value: held } = yield* run(onTarget((current) => current.current()));
        assert.deepStrictEqual(
            Option.map(held, ({ tree }) => [tree.sequence, tree.elements.map((element) => locator(element))]),
            Option.some([1, ['other']]),
        );
    }),
);

// --- [CLOSES]

it.effect('keeps a container a close older than its read names, and refuses its controls after a newer close', () =>
    Effect.gen(function* () {
        const { run } = yield* open({ read: () => Effect.succeed({ sequence: 8, elements: [container(1, 'main', { title: 'Canvas', children: [control(2, 'draw', { text: 'Draw' })] })] }) });
        const { value } = yield* run(target((selected) => selected.read()));
        const stale = value.close({ sequence: 5, ref: 1, facts: ['old'] });
        assert.deepStrictEqual(
            stale.nodes.map(({ element }) => element.ref),
            [1, 2],
        );
        const closed = stale.close({ sequence: 9, ref: 1, facts: ['closed', '2026-01-01'] });
        assert.deepStrictEqual(closed.nodes, []);
        const refusal = yield* Effect.flip(resolved(closed, 2));
        assertInstanceOf(refusal, AutomationError);
        assert.deepStrictEqual([refusal.reason._tag, refusal.values], ['notOpen', ['window Canvas 1', 'closed', '2026-01-01']]);
    }),
);

it.effect('keeps a close through an older page and follows the control only when the window opens again', () =>
    Effect.gen(function* () {
        const canvas = (ref: number) => container(ref, 'main', { title: 'Canvas', children: [control(ref + 1, 'draw', { text: 'Draw' })] });
        const reads = yield* Ref.make({ sequence: 8, elements: [canvas(1)] });
        const { run } = yield* open({ read: () => Ref.get(reads) });
        const { value } = yield* run(target(Effect.succeed));
        yield* run(value.read());
        yield* run(value.update((outline) => outline.close({ sequence: 9, ref: 1, facts: ['closed'] })));
        yield* Ref.set(reads, { sequence: 7, elements: [canvas(1), container(3, 'sidebar', { title: 'Layers', children: [] })] });
        const { value: page } = yield* run(value.read({ _tag: 'container', ref: 1 }));
        assert.deepStrictEqual(page.tree.elements.map(Struct.get('ref')), [3]);
        yield* run(value.update((outline) => outline.close({ sequence: 6, ref: 1, facts: ['earlier'] })));
        const { value: refusal } = yield* run(Effect.flip(value.resolveOrRef(2)));
        assertInstanceOf(refusal, AutomationError);
        assert.deepStrictEqual([refusal.reason._tag, refusal.values], ['notOpen', ['window Canvas 1', 'closed']]);
        yield* Ref.set(reads, { sequence: 10, elements: [canvas(11)] });
        const reopened = yield* run(value.read());
        const { live, element } = yield* resolved(reopened.value, 2);
        assert.deepStrictEqual([live, 'ref' in element ? element.ref : undefined], [true, 12]);
    }),
);

// --- [COLLECTIONS]

it.effect.each([{ total: 21 }, { total: 245 }])('finds the last of $total rows, reading each once and none again while the list stays as it was', ({ total }) =>
    Effect.gen(function* () {
        const requested = yield* Ref.make<readonly (typeof InterfaceTree.Scope.cases.rows.Type)[]>([]);
        const layers = Array.makeBy(total, (row) => control(100 + row, `layer-${row}`, { text: `Layer ${row + 1}`, kind: 'row' }));
        const showing = (rows: readonly InterfaceElement[]) => ({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [control(10, 'layers', { text: 'Layers', kind: 'collection', total, children: rows })] })] });
        const { call } = yield* open({
            read: Match.type<typeof InterfaceTree.Scope.Type>().pipe(
                Match.tag('application', () => Effect.succeed(showing(layers.slice(3, 5)))),
                Match.tag('rows', (page) => Effect.as(Ref.update(requested, Array.append(page)), showing(layers.slice(page.from, page.from + page.count)))),
                Match.orElse(() => Effect.succeed({ sequence: 1, elements: [] })),
            ),
        });
        yield* call('applications', { action: 'open', application: instance.instance });
        const { value } = yield* call('inspect', { find: `Layer ${total}` });
        assert.deepStrictEqual([value['items'], value['partialCollections']], [[{ ref: 99 + total, kind: 'row', label: `Layer ${total}` }], undefined]);
        const read = yield* Ref.get(requested);
        assert.deepStrictEqual(
            read.flatMap(({ from, count }) => Array.makeBy(count, (row) => from + row)),
            Array.makeBy(total, Function.identity),
        );
        yield* call('inspect', { find: 'Layer 1' });
        assert.deepStrictEqual(yield* Ref.get(requested), read);
    }),
);

it.effect('keeps the rows read before one page of a list failed, names the list as read in part, and reads it again at the next search', () =>
    Effect.gen(function* () {
        const refusal = AutomationError.of({ _tag: 'unanswered' }, 'rows');
        const hasFailed = yield* Ref.make(false);
        const layers = Array.makeBy(245, (row) => control(100 + row, `layer-${row}`, { text: `Layer ${row + 1}`, kind: 'row' }));
        const showing = (rows: readonly InterfaceElement[]) => ({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [control(10, 'layers', { text: 'Layers', kind: 'collection', total: layers.length, children: rows })] })] });
        const { call } = yield* open({
            read: Match.type<typeof InterfaceTree.Scope.Type>().pipe(
                Match.tag('application', () => Effect.succeed(showing([]))),
                Match.tag('rows', ({ from, count }) => Effect.flatMap(from === 0 ? Effect.succeed(true) : Ref.getAndSet(hasFailed, true), (isAnswered) => (isAnswered ? Effect.succeed(showing(layers.slice(from, from + count))) : Effect.fail(refusal)))),
                Match.orElse(() => Effect.succeed({ sequence: 1, elements: [] })),
            ),
        });
        yield* call('applications', { action: 'open', application: instance.instance });
        const { value } = yield* call('inspect', { find: 'Layer 20' });
        assert.deepStrictEqual(value['items'], [{ ref: 119, kind: 'row', label: 'Layer 20' }]);
        assert.deepStrictEqual(value['partialCollections'], [{ ref: 10, total: 245, read: { $error: { _tag: 'AutomationError', reason: 'unanswered', values: [], message: refusal.message } } }]);
        const again = yield* call('inspect', { find: 'Layer 245' });
        assert.deepStrictEqual([again.value['items'], again.value['partialCollections']], [[{ ref: 344, kind: 'row', label: 'Layer 245' }], undefined]);
    }),
);

// --- [MENUS]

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
        yield* run(target((selected) => selected.read()));
        yield* run(onTarget((selected) => selected.read({ _tag: 'menu', ref: 11 })));
        const { value } = yield* run(onTarget((selected) => selected.current()));
        const outline = yield* Effect.fromOption(value);
        assert.deepStrictEqual(
            outline.tree.elements.map(({ ref }) => ref),
            [1],
        );
        const node = yield* resolved(outline, 'Canvas > File menu > Export');
        assert.strictEqual(locator(node.element), 'export');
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
                    Match.tag('application', () => ({ sequence: 1, elements: [bar] })),
                    Match.tag('menu', ({ ref }) => menus.get(ref) ?? { sequence: 1, elements: [] }),
                    Match.orElse(() => ({ sequence: 1, elements: [] })),
                    Effect.succeed,
                ),
        });
        yield* run(target((selected) => selected.read()));
        const created = yield* run(onTarget((selected) => selected.resolve('File > New')));
        assert.deepStrictEqual([created.value.live, locator(created.value.element), created.value.path], [true, 'new', Option.some('File > New')]);
        const opener = yield* run(onTarget((selected) => selected.resolve('File')));
        assert.deepStrictEqual([opener.value.live, opener.value.element._tag, locator(opener.value.element)], [true, 'control', 'file']);
        const bold = yield* run(onTarget((selected) => selected.resolve('Format > Font > Bold')));
        assert.deepStrictEqual([bold.value.live, locator(bold.value.element), bold.value.path], [true, 'bold', Option.some('Format > Font > Bold')]);
        const recalled = index([], mapOf({ bar: entry('', { file: storedControl('File') }), menu: entry('File', { new: storedControl('New') }, { openers: [{ container: 'bar', control: 'file' }] }) }));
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
                    Match.tag('application', () => ({ sequence: 1, elements: [main, bar] })),
                    Match.when({ _tag: 'menu', ref: 11 }, () => ({ sequence: 2, elements: [populated] })),
                    Match.orElse(() => ({ sequence: 1, elements: [] })),
                    Effect.succeed,
                ),
        });
        yield* run(target((selected) => selected.read()));
        const created = yield* run(onTarget((selected) => selected.resolve('File > New')));
        assert.deepStrictEqual([created.value.live, locator(created.value.element), created.value.path], [true, 'new', Option.some('File > New')]);
    }),
);

// --- [RESOLUTION]

it.effect('takes a number it printed of a control for that control, though a window has it too, and a window root for the window', () =>
    Effect.gen(function* () {
        const windows = [window, { ...window, number: 8, container: 2 }];
        const shown = Instance.Watched.make(Struct.assign(instance, { state: Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows }) }));
        const moved = Instance.Watched.make(Struct.assign(shown, { referenceScope: '00000000-0000-4000-8000-000000000043' }));
        const showing = (ref: number) => [container(1, 'main', { title: 'Canvas', window: 7, children: [] }), container(2, 'copy', { title: 'Copy', window: 8, children: [control(ref, 'save', { text: 'Save' })] })];
        const session = yield* Ref.make({ watched: shown, elements: showing(7) });
        const { call, run, list } = yield* open({ running: [shown], read: () => Effect.map(Ref.get(session), ({ elements }) => ({ sequence: 1, elements })), client: { watch: () => Effect.map(Ref.get(session), Struct.get('watched')), intern: ({ locators }) => Effect.succeed(locators.map(() => 12)) } });
        yield* call('applications', { action: 'open', application: instance.instance });
        const subject = onTarget((current) => Effect.all([current.address(7, current.watched), current.address({ _tag: 'window', id: 7 }, current.watched), Effect.map(current.screenPointOf({ state: current.watched.state, container: 7, space: 'screen' }), (point) => point([1, 2]))]));
        yield* call('inspect');
        assert.deepStrictEqual<unknown>((yield* run(subject)).value, [{ element: 7 }, { window: 7 }, Result.succeed({ point: [1, 2], windows: [8], window: Option.some(8) })]);
        yield* Ref.set(session, { watched: moved, elements: showing(12) });
        yield* list([moved]);
        assert.deepStrictEqual<unknown>((yield* run(subject)).value, [{ element: 12 }, { window: 7 }, Result.succeed({ point: [1, 2], windows: [8], window: Option.some(8) })]);
    }),
);

it.effect('aims at a number no read printed as it stands, and refuses a label none carries', () =>
    Effect.gen(function* () {
        const { run } = yield* open({ read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: [] })] : [] }) });
        assert.deepStrictEqual((yield* run(target((selected) => selected.resolveOrRef(999)))).value, Result.fail(999));
        const { value } = yield* run(Effect.flip(onTarget((selected) => selected.resolveOrRef('Missing Control'))));
        assertTrue(Predicate.isTagged(value, 'SearchError'));
    }),
);

it.effect('registers remembered controls in one batch, each found again by the reference the server gave it', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (readonly string[])[]>([]);
        const { run } = yield* open({ client: { intern: ({ locators }) => Ref.update(requests, Array.append(locators)).pipe(Effect.as([88, 61])) } });
        const gallery = index([], mapOf({ closed: entry('Gallery', { past: storedControl('Past'), older: storedControl('Older') }) }));
        const { value: selected } = yield* run(target(Effect.succeed));
        yield* run(selected.modify(() => [undefined, Option.some(new InterfaceOutline({ ...gallery, ...selected.association }))]));
        const { value } = yield* run(selected.intern(['past', 'older']));
        const { value: current } = yield* run(selected.current());
        const outline = yield* Effect.fromOption(current);
        assert.deepStrictEqual(yield* Ref.get(requests), [['past', 'older']]);
        assert.deepStrictEqual(value, HashMap.make(['past', 88], ['older', 61]));
        assert.deepStrictEqual([yield* resolved(outline, 88), yield* resolved(outline, 61)], [yield* resolved(gallery, 'Gallery > Past'), yield* resolved(gallery, 'Gallery > Older')]);
    }),
);
