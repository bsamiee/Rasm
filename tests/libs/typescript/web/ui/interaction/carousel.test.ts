import { assert, it } from '@effect/vitest';
import { Carousel } from '@rasm/web-ui/interaction/carousel';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Effect } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Story } from 'effect/ui/testing';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'tells its parent about requested or newly rested slides without duplicate movement',
    Effect.fnUntraced(function* () {
        const story = yield* Story.make(Carousel, { count: 3, selected: 1 });
        story.send({ _tag: 'Rested', index: 1 });
        assert.deepStrictEqual(story.current.emitted, []);
        story.send({ _tag: 'Requested', index: 2 }).emitted({ _tag: 'Moved', index: 2 });
        assert.deepStrictEqual(story.current.model, { current: 1 });
        story.send({ _tag: 'Rested', index: 2 }).emitted({ _tag: 'Moved', index: 2 });
        assert.deepStrictEqual(story.current.model, { current: 2 });
    }),
);

it('makes only the rested slide available to accessibility in an RTL locale', () => {
    const scene = HtmlScene.start(
        Carousel,
        { count: 3, selected: 1 },
        { elements: Html.vocabulary, view: (p, h) => p.root(h.div).children(p.viewport(h.div).children([0, 1, 2].map((index) => p.slide(h.div.key(`${index}`), index).children(h.button(`Item ${index}`)))), p.status(h.output), p.previous(h.button), p.next(h.button)) },
    ).shared(LocaleProvider, new Intl.Locale('fa'));
    scene.expect(HtmlLocator.role('button', { name: 'Item 1' })).toExist();
    scene.expect(HtmlLocator.role('button', { name: 'Item 0' })).toBeAbsent();
    scene.expect(HtmlLocator.role('button', { name: 'Item 2' })).toBeAbsent();
    scene.expect(HtmlLocator.role('status')).toHaveText('۲ از ۳');
    scene.expect(HtmlLocator.role('button', { name: 'اسلاید قبلی' })).toExist();
    assert.lengthOf(scene.current.all(HtmlLocator.role('button', { name: 'اسلاید بعدی' })), 1);
});
