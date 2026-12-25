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

const held = (story: Shown) => story.current.model.entries.map(({ key, phase }) => (phase === 'leaving' ? `(${key})` : key)).join('');

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { rule: 'after the item each one followed', steps: ['abcd', 'axd'], shown: 'a(b)(c)xd' },
    { rule: 'first once nothing before them stays', steps: ['abc', 'c'], shown: '(a)(b)c' },
    { rule: 'behind an item that moved', steps: ['abc', 'ca'], shown: 'ca(b)' },
    { rule: 'in their order as more follow', steps: ['abcd', 'acd', 'cd', 'xcd'], shown: '(a)(b)xcd' },
    { rule: 'back in the list as they return', steps: ['abc', 'ac', 'abc'], shown: 'abc' },
])('holds leaving items $rule', ({ steps: [first = '', ...rest], shown }) => {
    assert.strictEqual(held(rest.reduce(show, Story.start(Letters, { items: [...first] }))), shown);
});

it('drops an item once its exit ends, unless it returned, and settles with the last one', () => {
    const story = exit(show(show(Story.start(Letters, { items: ['a', 'b', 'c'] }), 'c'), 'ac'));

    assert.strictEqual(held(story), 'a(b)c');
    assert.deepStrictEqual(story.current.emitted, []);
    exit(story);
    assert.strictEqual(held(story), 'ac');
    assert.deepStrictEqual(story.current.emitted, [{ _tag: 'Settled' }]);
});

it('shows leaving items alone while its list waits', () => {
    const parts = (story: Shown) => Story.parts(Letters, { props: story.current.props, model: story.current.model }).items.map(({ key }) => key);
    const story = show(Story.start(Letters, { items: ['a', 'b'], wait: true }), 'bc');

    assert.deepStrictEqual(parts(story), ['a']);
    exit(story);
    assert.deepStrictEqual(parts(story), ['b', 'c']);
});
