import { assert, it } from '@effect/vitest';
import { SpatialNavigation } from '@rasm/web-ui/interaction/spatial-navigation';
import { Effect, Option, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const rect = (left: number, top: number) => ({ left, top, right: left + 10, bottom: top + 10 });

const grid = [rect(0, 0), rect(20, 0), rect(40, 0), rect(0, 20), rect(20, 20), rect(40, 20)];

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'selects the adjacent row or column and the row/grid endpoints regardless of translation and spacing',
    {
        x: Schema.Int.check(Schema.isBetween({ minimum: -500, maximum: 500 })),
        y: Schema.Int.check(Schema.isBetween({ minimum: -500, maximum: 500 })),
        width: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 100 })),
        height: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 100 })),
        gapX: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 50 })),
        gapY: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 50 })),
    },
    ({ x, y, width, height, gapX, gapY }) => {
        const cells = Array.from({ length: 6 }, (_, index) => {
            const left = x + (index % 3) * (width + gapX);
            const top = y + Math.floor(index / 3) * (height + gapY);
            return { left, top, right: left + width, bottom: top + height };
        });
        const moves = [
            [4, 'left', 3],
            [1, 'right', 2],
            [4, 'up', 1],
            [1, 'down', 4],
            [4, 'rowStart', 3],
            [4, 'rowEnd', 5],
            [4, 'gridStart', 0],
            [1, 'gridEnd', 5],
        ] as const;
        assert.deepStrictEqual(
            moves.map(([at, move]) => SpatialNavigation.move(cells, at, move)),
            moves.map((move) => Option.some(move[2])),
        );
    },
    { arbitrary: { seed: 1729 } },
);

it('reverses rowStart and rowEnd in RTL mode', () => {
    assert.deepStrictEqual(SpatialNavigation.move(grid, 4, { key: 'rowStart', rtl: true }), Option.some(5));
    assert.deepStrictEqual(SpatialNavigation.move(grid, 4, { key: 'rowEnd', rtl: true }), Option.some(3));
});

it.each([
    [0, 'left'],
    [5, 'down'],
    [0, 'gridStart'],
    [9, 'right'],
] as const)('has no move from %i toward %s', (at, move) => {
    assert.deepStrictEqual(SpatialNavigation.move(grid, at, move), Option.none());
});

it('prefers a deeply aligned horizontal candidate over a nearby diagonal and breaks ties by document order', () => {
    const candidates = [rect(0, 0), rect(12, 14), rect(70, 0), rect(70, 0)];
    assert.deepStrictEqual(SpatialNavigation.move(candidates, 0, 'right'), Option.some(2));
    assert.deepStrictEqual(SpatialNavigation.move([rect(0, 0), rect(5, 0)], 0, 'right'), Option.none());
});

it.each([
    { focus: 'item', item: '0', widget: '-1', key: 'ArrowRight', consumed: true },
    { focus: 'item', item: '0', widget: '-1', key: 'Enter', consumed: true },
    { focus: 'cell', item: '0', widget: '-1', key: 'Enter', consumed: true },
    { focus: 'widget', item: '-1', widget: '0', key: 'ArrowRight', consumed: true },
    { focus: 'entered', item: '-1', widget: '0', key: 'Escape', consumed: true },
    { focus: 'within', item: '-1', widget: '0', key: 'ArrowRight', consumed: false },
] as const)('keeps one roving tab stop and handles navigation keys in $focus focus mode', ({ focus, item, widget, key, consumed }) => {
    const scene = HtmlScene.start(
        SpatialNavigation,
        { focused: 1 },
        {
            elements: Html.vocabulary,
            view: (p, h) =>
                p.grid(h.div).children(
                    [0, 1].map((index) =>
                        p
                            .item(h.div.key(`${index}`), index)
                            .attr('id', `cell-${index}`)
                            .children(p.widget(h.button, index).children(`Edit ${index}`)),
                    ),
                ),
        },
    ).given({ focused: 1, focus });
    scene.expect(Locator.attr('id', 'cell-1')).toHaveAttribute('tabindex', item);
    scene.expect(HtmlLocator.role('button', { name: 'Edit 1' })).toHaveAttribute('tabindex', widget);
    scene.expect(Locator.attr('id', 'cell-0')).toHaveAttribute('tabindex', '-1');
    scene.expect(HtmlLocator.role('button', { name: 'Edit 0' })).toHaveAttribute('tabindex', '-1');
    assert.lengthOf(scene.current.all(Locator.attr('tabindex', '0')), 1);
    scene.keydown(Locator.attr('id', 'cell-1'), key);
    assert.strictEqual(scene.current.defaultPrevented, consumed);
});

it.effect(
    'emits focus index changes once rather than emitting on crossing into a widget in the same cell',
    Effect.fnUntraced(function* () {
        const story = yield* Story.make(SpatialNavigation, { focused: 0 });
        story.given({ focused: 0, focus: 'cell' });
        story.send({ _tag: 'Rested', index: 0, focus: 'entered' }).expectNone();
        assert.deepStrictEqual(story.current.emitted, []);
        story.send({ _tag: 'Rested', index: 1, focus: 'item' }).emitted({ _tag: 'Moved', index: 1 });
        assert.deepStrictEqual(story.current.model, { focused: 1, focus: 'item' });
    }),
);
