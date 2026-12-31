import { assert, it } from '@effect/vitest';
import { Presence } from '@rasm/web-motion/presence';
import { Array, Function, Schema } from 'effect';
import { HtmlCommand } from 'effect/ui/html';
import { Story } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

type Shown = ReturnType<typeof Story.start<typeof Letters>>;

// --- [FIXTURES] ------------------------------------------------------------------------

const Letters = Presence.of({ item: Schema.String, key: Function.identity });

const show = (story: Shown, items: string) => {
    const changed = story.props({ ...story.current.props, items: [...items] });
    return changed.current.pending.length === 0 ? changed : changed.keepPending(HtmlCommand.WaitForAnimations);
};

const exit = (story: Shown) => story.resolve(HtmlCommand.WaitForAnimations, { found: true });
const acknowledge = (story: Shown) => (story.current.emitted.length === 0 ? story : story.emitted({ _tag: 'Settled' }));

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

it('shows leaving items alone while its list waits, and nothing of a list that came and went meanwhile', () => {
    const story = show(show(Story.start(Letters, { items: ['a', 'b'], wait: true }), 'bc'), 'de');

    assert.strictEqual(shown(story), '(a)');
    const ended = exit(story);
    assert.strictEqual(shown(ended), 'de');
    assert.deepStrictEqual(story.current.model.entered, ['d', 'e']);
});

it.prop(
    'draws each item once, in the order given, and holds one that left until its exit ends, through any order of changes and ends',
    { steps: Schema.Array(Schema.Union([Schema.Literal('end'), Schema.Array(Schema.Literals(['a', 'b', 'c', 'd'])).check(Schema.isUnique())])).check(Schema.isMaxLength(12)), wait: Schema.Boolean },
    ({ steps, wait }) => {
        const opened: { readonly story: Shown; readonly given: readonly string[]; readonly held: readonly string[]; readonly exits: readonly string[] } = { story: Story.start(Letters, { items: ['a', 'b', 'c'], wait }), given: ['a', 'b', 'c'], held: [], exits: [] };
        steps.reduce((before, step) => {
            const { story, given, held, exits } = before;
            const drawn = wait && held.length > 0 ? held : Array.dedupe([...given, ...held]);
            const left = Array.difference(drawn, step === 'end' ? drawn : step);
            const [ended, ...running] = exits;
            const changed = step === 'end' ? { story: ended === undefined ? story : exit(story), given, held: held.filter((letter) => letter !== ended), exits: running } : { story: show(story, step.join('')), given: step, held: left, exits: [...exits, ...Array.difference(left, held)] };
            const entries = Story.parts(Letters, { props: changed.story.current.props, model: changed.story.current.model }).items;
            const [staying, leaving] = [false, true].map((isLeaving) => entries.filter((entry) => entry.leaving === isLeaving).map(({ key }) => key));

            assert.lengthOf(changed.story.current.emitted, held.length > 0 && changed.held.length === 0 && step === 'end' ? 1 : 0);
            assert.sameMembers(leaving ?? [], [...changed.held]);
            assert.deepStrictEqual(staying, wait && changed.held.length > 0 ? [] : [...changed.given]);
            return { ...changed, story: acknowledge(changed.story) };
        }, opened);
    },
);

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
