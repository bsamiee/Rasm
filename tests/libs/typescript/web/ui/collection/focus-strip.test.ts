import { assert, it } from '@effect/vitest';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Option, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const spec = FocusStrip.Layout.make({ heroWidth: 200, neighborScale: 0.8, heroGap: 16, outerGap: 8, mode: 'spatial-anchor', slots: 5 });
const rows = ['A', 'B', 'C', 'D', 'E'];
const stripLayout = FocusStrip.Layout.make({ heroWidth: 160, neighborScale: 0.8, heroGap: 12, outerGap: 8, mode: 'spatial-anchor', slots: 3 });

// --- [MODELS] --------------------------------------------------------------------------

const Strip = FocusStrip.of(Schema.String);

// --- [COMPOSITION] ---------------------------------------------------------------------

it('places hero at scale 1 and neighbors at neighborScale with compositor-only offsets', () => {
    const placed = FocusStrip.place(spec, { count: 3, active: 1 });
    assert.strictEqual(placed.heroX, 0);
    assert.deepStrictEqual(
        placed.items.map(({ index, scale, active }) => ({ index, scale, active })),
        [
            { index: 0, scale: 0.8, active: false },
            { index: 1, scale: 1, active: true },
            { index: 2, scale: 0.8, active: false },
        ],
    );
    assert.deepStrictEqual(
        placed.items.map(({ x }) => x),
        [-196, 0, 196],
    );
    const rtl = FocusStrip.place(spec, { count: 3, active: 0, rtl: true });
    const ltr = FocusStrip.place(spec, { count: 3, active: 0, rtl: false });
    assert.strictEqual(rtl.heroX, -ltr.heroX);
});

it('computes sliding windows with accurate before and after overflow counts', () => {
    const first = FocusStrip.window({ count: 10, active: 0, slots: 5, mode: 'spatial-anchor' });
    assert.deepStrictEqual(first, { start: 0, end: 5, beforeCount: 0, afterCount: 5 });
    const stayed = FocusStrip.window({ count: 10, active: 3, slots: 5, mode: 'spatial-anchor', previous: first });
    assert.deepStrictEqual(stayed, { start: 0, end: 5, beforeCount: 0, afterCount: 5 });
    const shifted = FocusStrip.window({ count: 10, active: 6, slots: 5, mode: 'spatial-anchor', previous: stayed });
    assert.deepStrictEqual(shifted, { start: 2, end: 7, beforeCount: 2, afterCount: 3 });
    assert.deepStrictEqual(FocusStrip.Window.make(shifted), shifted);
    assert.strictEqual(FocusStrip.slotsFor({ availableWidth: 1040, heroWidth: 224, neighborScale: 0.825, padding: 24, gap: 12, bounds: { minimum: 1, maximum: 5 } }), 5);
});

it('selects deterministic heirs on removal, steps back, and page-jumps via step', () => {
    const previous = ['a', 'b', 'c', 'd'];
    assert.deepStrictEqual(FocusStrip.reconcile(['a', 'c', 'd'], Option.some('b'), previous), Option.some('c'));
    assert.deepStrictEqual(FocusStrip.reconcile(['a', 'b', 'c'], Option.some('d'), previous), Option.some('c'));
    assert.deepStrictEqual(FocusStrip.step(previous, { activeId: Option.some('b'), delta: -1 }), Option.some('a'));
    assert.deepStrictEqual(FocusStrip.step(previous, { activeId: Option.some('a'), delta: 2, wrap: false }), Option.some('c'));
});

it.prop(
    'maintains window containment, overflow accounting, and RTL mirroring for any strip geometry',
    {
        count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 20 })),
        slots: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 7 })),
        activeRatio: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 19 })),
        heroWidth: Schema.Int.check(Schema.isBetween({ minimum: 60, maximum: 320 })),
        mode: Schema.Literals(['spatial-anchor', 'center-locked']),
    },
    ({ count, slots, activeRatio, heroWidth, mode }) => {
        const active = activeRatio % count;
        const layout = FocusStrip.Layout.make({ heroWidth, neighborScale: 0.8, heroGap: 12, outerGap: 8, mode, slots });
        const range = FocusStrip.window({ count, active, slots, mode });
        assert.strictEqual(range.beforeCount, range.start);
        assert.strictEqual(range.afterCount, count - range.end);
        assert.strictEqual(range.end - range.start, Math.min(count, slots));
        assert.isAtLeast(active, range.start);
        assert.isBelow(active, range.end);
        const ltr = FocusStrip.place(layout, { count, active, window: range, rtl: false });
        const rtl = FocusStrip.place(layout, { count, active, window: range, rtl: true });
        assert.strictEqual(rtl.heroX, -ltr.heroX + 0);
        assert.strictEqual(ltr.items.filter((item) => item.active).length, 1);
    },
    { arbitrary: { seed: 2028 } },
);

it('renders windowed focus strip items with overflow counts and emits selection and activation', () => {
    const stripItems = rows.map((id) => ({ id, value: id, label: `Tab ${id}` }));
    const scene = HtmlScene.start(
        Strip,
        { items: stripItems, label: 'Open tabs', layout: stripLayout },
        {
            elements: Html.vocabulary,
            view: (p, h) =>
                p.root(h.div).children(
                    p.overflowStart(h.button).children(`${p.window.beforeCount}`),
                    p.items.map((entry) => p.item(h.div.key(entry.id), entry).children(entry.label)),
                    p.overflowEnd(h.button).children(`${p.window.afterCount}`),
                ),
        },
    );
    scene.expect(Locator.attr('data-focus-strip')).toHaveAttribute('data-overflow-end', '2');
    scene.expect(Locator.attr('data-focus-strip-overflow', 'start')).toBeDisabled();
    scene.expect(Locator.attr('data-focus-strip-overflow', 'end')).toBeDisabled(false);
    assert.lengthOf(scene.current.all(HtmlLocator.role('option')), 3);
    const listbox = HtmlLocator.role('listbox', { name: 'Open tabs' });
    scene.keydown(listbox, 'ArrowRight').emitted({ _tag: 'SelectionChanged', selection: Option.some({ id: 'B', index: 1 }) });
    scene.keydown(listbox, 'End').emitted({ _tag: 'SelectionChanged', selection: Option.some({ id: 'E', index: 4 }) }, { _tag: 'WindowChanged', start: 2, end: 5, beforeCount: 2, afterCount: 0 });
    scene.keydown(listbox, 'Home').emitted({ _tag: 'SelectionChanged', selection: Option.some({ id: 'A', index: 0 }) }, { _tag: 'WindowChanged', start: 0, end: 3, beforeCount: 0, afterCount: 2 });
    scene.keydown(listbox, 'Enter').emitted({ _tag: 'Activated', id: 'A', value: 'A', index: 0 });
});

it('arms focus strip pointer selection only after genuine movement and locks on keyboard step', () => {
    const stripItems = rows.map((id) => ({ id, value: id, label: `Tab ${id}` }));
    const scene = HtmlScene.start(Strip, { items: stripItems, label: 'Open tabs', layout: stripLayout }, { elements: Html.vocabulary, view: (p, h) => p.root(h.div).children(p.items.map((entry) => p.item(h.div.key(entry.id), entry).children(entry.label))) });
    const listbox = HtmlLocator.role('listbox', { name: 'Open tabs' });
    const tabB = HtmlLocator.role('option', { name: 'Tab B' });
    const tabC = HtmlLocator.role('option', { name: 'Tab C' });
    scene.fire(tabB, 'pointerenter');
    assert.deepStrictEqual(scene.current.emitted, []);
    scene.fire(listbox, 'pointermove', { x: 10, y: 20 });
    scene.fire(listbox, 'pointermove', { x: 10, y: 20 });
    scene.fire(tabB, 'pointerenter');
    assert.deepStrictEqual(scene.current.emitted, []);
    scene.fire(listbox, 'pointermove', { x: 18, y: 20 });
    scene.fire(tabB, 'pointerenter').emitted({ _tag: 'SelectionChanged', selection: Option.some({ id: 'B', index: 1 }) });
    scene.keydown(listbox, 'ArrowLeft').emitted({ _tag: 'SelectionChanged', selection: Option.some({ id: 'A', index: 0 }) });
    scene.fire(tabC, 'pointerenter');
    assert.deepStrictEqual(scene.current.emitted, []);
});

it.effect('checks FocusStrip invariants across generated stories with Story.check', () => {
    const stripItems = rows.map((id) => ({ id, value: id, label: `Tab ${id}` }));
    return Story.check(
        Strip,
        { items: stripItems, label: 'Open tabs', layout: stripLayout },
        {
            seed: 2030,
            runs: 40,
            messages: Schema.TaggedUnion({
                Stepped: { delta: Schema.Literals([-1, 1]) },
                Paged: { direction: Schema.Literals([-1, 1]) },
                JumpedEdge: { edge: Schema.Literals(['start', 'end']) },
                PointerMoved: { x: Schema.Literals([10, 20]), y: Schema.Literal(10) },
                Selected: { id: Schema.Literals(['A', 'B', 'C', 'D', 'E']), source: Schema.Literals(['keyboard', 'pointer']) },
                ActivatedCurrent: {},
            }),
            invariant: ({ model }) => {
                const activeIndex = Option.match(model.activeId, { onNone: () => -1, onSome: (id) => stripItems.findIndex((entry) => entry.id === id) });
                assert.strictEqual(model.window.beforeCount, model.window.start);
                assert.strictEqual(model.window.afterCount, stripItems.length - model.window.end);
                assert.strictEqual(model.window.end - model.window.start, stripLayout.slots);
                assert.isAtLeast(activeIndex, model.window.start);
                assert.isBelow(activeIndex, model.window.end);
            },
        },
    );
});
