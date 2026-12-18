import { assert, it } from '@effect/vitest';
import { Reorderable } from '@rasm/web-ui/collection/reorderable';
import { Messages } from '@rasm/web-ui/messages';
import { Effect, Option, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Story } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const rows = ['A', 'B', 'C', 'D', 'E'];

// --- [MODELS] --------------------------------------------------------------------------

const Reorder = Reorderable.of({ item: Schema.String, key: (item) => item, label: (item) => item });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'moves disjoint selections as one contiguous stable block',
    Effect.fnUntraced(function* () {
        const story = yield* Story.make(Reorder, { items: rows, role: 'list', label: 'Sheets' });
        story.send({ _tag: 'Selected', keys: ['D'] }).emitted({ _tag: 'Toggled', selected: ['D'] });
        story.send({ _tag: 'Selected', keys: ['D', 'B'] }).emitted({ _tag: 'Toggled', selected: ['B', 'D'] });
        story.send({ _tag: 'Moved', at: 2 }).emitted({ _tag: 'Reordered', items: ['A', 'C', 'B', 'D', 'E'] });
        story.send({ _tag: 'Reordered', from: 2, to: 0 }).emitted({ _tag: 'Reordered', items: ['C', 'A', 'B', 'D', 'E'] });
        story.send({ _tag: 'Reordered', from: 3, to: 0 }).emitted({ _tag: 'Reordered', items: ['B', 'D', 'A', 'C', 'E'] });
        story.send({ _tag: 'Selected', keys: ['D'] }).emitted({ _tag: 'Toggled', selected: ['D'] });
        assert.deepStrictEqual(story.current.model.selected, ['D']);
    }),
);

it('localizes horizontal movement and only offers insertion positions after removing the selection', () => {
    const scene = HtmlScene.start(
        Reorder,
        { items: rows, role: 'list', label: 'Sheets', orientation: 'horizontal' },
        {
            elements: Html.vocabulary,
            view: (p, h) =>
                h.div(
                    p.list(h.div).children(rows.map((item) => p.row({ element: h.div.key(item), item }).children(p.select(h, { item, view: (checkbox) => checkbox.root(h.button) })))),
                    p.actions(h.div).children(p.move(h.button, 'earlier'), p.move(h.button, 'later'), p.moveTo(h.select).children(p.positions.map((at) => p.position(h.option.key(`${at}`), at)))),
                ),
        },
    )
        .given({ selected: ['A', 'C'], moved: Option.none(), focused: Option.none() })
        .shared(Messages.Locale, new Intl.Locale('ar'));
    scene.expect(HtmlLocator.role('checkbox', { name: 'تحديد A' })).toHaveAttribute('aria-checked', 'true');
    scene.expect(HtmlLocator.role('button', { name: 'نقل لليمين' })).toExist();
    scene.expect(HtmlLocator.role('button', { name: 'نقل لليسار' })).toExist();
    assert.lengthOf(scene.current.all(HtmlLocator.role('option')), 4);
});
