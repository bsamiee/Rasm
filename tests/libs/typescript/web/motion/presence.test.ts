import { assert, it } from '@effect/vitest';
import { Presence } from '@rasm/web-motion/presence';
import { Function, Schema } from 'effect';
import { HtmlCommand } from 'effect/ui/html';
import { Story } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Letters = Presence.of({ item: Schema.String, key: Function.identity });

type Shown = ReturnType<typeof Story.start<typeof Letters>>;

const show = (story: Shown, items: string) => story.props({ ...story.current.props, items: [...items] }).keepPending(HtmlCommand.WaitForAnimations);

const exit = (story: Shown) => story.resolve(HtmlCommand.WaitForAnimations, { found: true });

const shown = (story: Shown) =>
    Story.parts(Letters, { props: story.current.props, model: story.current.model })
        .items.map(({ key, leaving }) => (leaving ? `(${key})` : key))
        .join('');

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { rule: 'after the item each one followed', steps: ['abcd', 'axd'], drawn: 'a(b)(c)xd' },
    { rule: 'first once nothing before them stays', steps: ['abc', 'c'], drawn: '(a)(b)c' },
    { rule: 'behind an item that moved', steps: ['abc', 'ca'], drawn: 'ca(b)' },
    { rule: 'in their order as more follow', steps: ['abcd', 'acd', 'cd', 'xcd'], drawn: '(a)(b)xcd' },
    { rule: 'back in the list as they return', steps: ['abc', 'ac', 'abc'], drawn: 'abc' },
])('holds leaving items $rule', ({ steps: [first = '', ...rest], drawn }) => {
    assert.strictEqual(shown(rest.reduce(show, Story.start(Letters, { items: [...first] }))), drawn);
});

it('drops an item once its exit ends, unless it returned, and settles with the last one', () => {
    const story = exit(show(show(Story.start(Letters, { items: ['a', 'b', 'c'] }), 'c'), 'ac'));

    assert.strictEqual(shown(story), 'a(b)c');
    assert.deepStrictEqual(story.current.emitted, []);
    exit(story);
    assert.strictEqual(shown(story), 'ac');
    assert.deepStrictEqual(story.current.emitted, [{ _tag: 'Settled' }]);
});

it('shows leaving items alone while its list waits', () => {
    const story = show(Story.start(Letters, { items: ['a', 'b'], wait: true }), 'bc');

    assert.strictEqual(shown(story), '(a)');
    exit(story);
    assert.strictEqual(shown(story), 'bc');
});

it('lets an item enter once, and no more as its list changes around it', () => {
    const entering = (story: Shown) =>
        Story.parts(Letters, { props: story.current.props, model: story.current.model })
            .items.filter(({ key }) => story.current.model.entered.includes(key))
            .map(({ key }) => key)
            .join('');
    const story = Story.start(Letters, { items: ['a', 'b'] }).props({ items: ['a', 'c', 'b'] });

    assert.strictEqual(entering(story), 'c');
    assert.strictEqual(entering(story.props({ items: ['b', 'c', 'a'] })), '');
});
