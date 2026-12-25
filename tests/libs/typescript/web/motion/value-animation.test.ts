import { assert, it } from '@effect/vitest';
import { Transition } from '@rasm/web-motion/transition';
import { ValueAnimation } from '@rasm/web-motion/value-animation';
import { Story } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const props = { from: 0, to: 100, transition: Transition.spring('300 millis') };

const advance = (story: ReturnType<typeof Story.start<typeof ValueAnimation>>, frames: number) => Array.from({ length: frames }).reduce<typeof story>((moved) => moved.send({ _tag: 'Advanced', delta: 16 }), story);

const frames = Math.ceil(props.transition.timing().duration / 16);

const shown = (story: ReturnType<typeof Story.start<typeof ValueAnimation>>) => Story.parts(ValueAnimation, { props: story.current.props, model: story.current.model });

// --- [TESTS] ---------------------------------------------------------------------------

it('listens to frames until it reaches its number, reports it once, and starts again from there', () => {
    const story = advance(Story.start(ValueAnimation, props), frames - 1);

    assert.lengthOf(story.current.subscriptions(), 2);
    assert.deepStrictEqual(story.current.emitted, []);
    advance(story, 1);
    assert.deepStrictEqual(shown(story), { value: 100, velocity: 0, settled: true });
    assert.lengthOf(story.current.subscriptions(), 1);
    assert.deepStrictEqual(story.current.emitted, [{ _tag: 'Settled', value: 100 }]);
    story.emitted({ _tag: 'Settled', value: 100 }).props({ ...props, to: 40 });
    assert.strictEqual(shown(story).value, 100);
    assert.lengthOf(story.current.subscriptions(), 2);
});

it('carries its speed past a target that moves back', () => {
    const story = advance(Story.start(ValueAnimation, props), 6);
    const reached = shown(story).value;

    assert.strictEqual(shown(story.props({ ...props, to: 0 })).value, reached);
    assert.isAbove(shown(advance(story, 1)).value, reached);
});

it('keeps its place when its pace changes on the way', () => {
    const story = advance(Story.start(ValueAnimation, props), 6);
    const reached = shown(story).value;

    assert.strictEqual(shown(story.props({ ...props, transition: Transition.spring('4 seconds') })).value, reached);
});

it('shows a number given without a start at rest', () => {
    const { from: _, ...arrived } = props;

    assert.deepStrictEqual(shown(Story.start(ValueAnimation, arrived)), { value: 100, velocity: 0, settled: true });
});

it('reports a number that arrives at once', () => {
    const still = { ...props, transition: Transition.instant };
    const story = Story.start(ValueAnimation, still);

    assert.deepStrictEqual(story.props({ ...still, to: 40 }).current.emitted, [{ _tag: 'Settled', value: 40 }]);
    assert.strictEqual(shown(story).value, 40);
});
