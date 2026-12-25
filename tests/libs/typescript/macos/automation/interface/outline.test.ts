import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { Effect, Option, Predicate, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEntry = Schema.decodeUnknownSync(InterfaceMap.Entry);
const locator = (element: ReturnType<InterfaceOutline['recall']>[number]['element']) => ('locator' in element ? element.locator : undefined);
const resolved = (held: InterfaceOutline, at: number | string) => Effect.fromResult(held.resolve(at));

// --- [FIXTURES] ------------------------------------------------------------------------

const stats = (first = '2026-01-01T00:00:00Z') => ({ seen: 1, missed: 0, first, last: first, lastOpened: first, persistent: true, unexplained: [] });
const remembered = (text: string, { first }: { readonly first?: string } = {}) => ({ kind: 'action', role: 'AXButton', positional: false, label: { text }, stats: stats(first) });
const entry = (title: string, controls: Readonly<Record<string, unknown>>, { openers = [] }: { readonly openers?: readonly { readonly container: string; readonly control: string }[] } = {}) =>
    decodeEntry({ container: { title, kind: 'window', modal: false, readings: [], stats: stats(), openers: openers.map((opener) => ({ ...opener, stats: stats() })) }, controls });
const container = (ref: number, at: string, options: { readonly title: string; readonly children: readonly InterfaceElement[] }) => InterfaceElement.cases.container.make({ ref, locator: at, kind: 'window', ...options });
const control = (ref: number, at: string, { text, ...options }: { readonly text: string } & Partial<typeof InterfaceElement.cases.control.Type>) => InterfaceElement.cases.control.make({ ref, locator: at, label: { text }, kind: 'action', ...options });
const mapOf = (containers: InterfaceMap['containers']) => new InterfaceMap({ application: InterfaceMap.empty.application, containers });
const index = (elements: readonly InterfaceElement[], map = InterfaceMap.empty) => InterfaceOutline.make({ instance: Instance.fields.instance.make('123@456'), tree: { sequence: 0, elements }, map });

// --- [TESTS] ---------------------------------------------------------------------------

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
        assert.deepStrictEqual([locator(first.element), locator(second.element), second.uniquePath], ['first', 'second', Option.some('Gallery > Paint #2')]);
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

it.effect('keeps an open container a late read shows beneath a parent read again since', () =>
    Effect.gen(function* () {
        const layers = container(2, 'layers', { title: 'Layers', children: [control(3, 'eye', { text: 'Visibility' })] });
        const first = index([]).merge({ sequence: 5, elements: [container(1, 'main', { title: 'Canvas', children: [] }), layers] }, { _tag: 'application' });
        const newer = first.merge({ sequence: 9, elements: [container(1, 'main', { title: 'Canvas', children: [] })] }, { _tag: 'container', ref: 1 });
        const late = newer.merge({ sequence: 7, elements: [container(1, 'main', { title: 'Canvas', children: [layers] })] }, { _tag: 'application' });
        const found = yield* resolved(late, 'Layers > Visibility');
        assert.deepStrictEqual([found.live, locator(found.element)], [true, 'eye']);
    }),
);

it('serves the menu of this build where an earlier build had another under the same opener', () => {
    const menuOf = (lastBuild: string) => {
        const { container: menu, controls } = entry('File', {}, { openers: [{ container: 'main', control: 'file' }] });
        return { controls, container: { ...menu, kind: 'menu' as const, stats: { ...menu.stats, lastBuild: Option.some(lastBuild) } } };
    };
    const map = new InterfaceMap({ application: { ...InterfaceMap.empty.application, builds: ['2', '1'] }, containers: { current: menuOf('2'), earlier: menuOf('1') } });
    assert.deepStrictEqual(
        Option.map(map.menu('file'), (menu) => menu.locator),
        Option.some('current'),
    );
});
