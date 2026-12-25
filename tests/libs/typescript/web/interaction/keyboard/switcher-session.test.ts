import { assert, it } from '@effect/vitest';
import { SwitcherSession } from '@rasm/web-interaction/keyboard/switcher-session';
import { Array } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const { Event, State } = SwitcherSession;

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { given: 'a tap before anything shows', events: [Event.Invoked(), Event.Released()], state: State.cases.Committed.make({}) },
    { given: 'a modifier let go over an open list', events: [Event.Invoked(), Event.Revealed(), Event.Invoked(), Event.Released()], state: State.cases.Committed.make({}) },
    { given: 'a search typed before the modifier is let go', events: [Event.Invoked(), Event.Typed({ text: 'p' }), Event.Typed({ text: 'l' }), Event.Released()], state: State.cases.Latched.make({ query: 'pl', isModifierHeld: false }) },
    { given: 'a search edited with the modifier still down', events: [Event.Invoked(), Event.Typed({ text: 'p' }), Event.Queried({ query: '' })], state: State.cases.Latched.make({ query: '', isModifierHeld: true }) },
    { given: 'another step after a search', events: [Event.Queried({ query: 'plan' }), Event.Invoked(), Event.Released()], state: State.cases.Committed.make({}) },
    { given: 'a delay that ends after the release', events: [Event.Invoked(), Event.Released(), Event.Revealed()], state: State.cases.Committed.make({}) },
    { given: 'a letter with nothing open', events: [Event.Typed({ text: 'p' })], state: State.cases.Idle.make({}) },
])('ends in $state._tag after $given', ({ events, state }) => {
    assert.deepStrictEqual(Array.reduce(events, SwitcherSession.initial, SwitcherSession.transition), state);
});
