import { assert, it } from '@effect/vitest';
import { Effect, Schema, Stream } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';
import { NamedStates } from '#/web/named-states';

// --- [FIXTURES] ------------------------------------------------------------------------

const Outlives = Mount.make('Outlives', {}, (_node: HTMLElement) => Stream.fromEventListener(globalThis, 'resize').pipe(Stream.runDrain, Effect.forkDetach, Effect.as(Component.noop)));

const Message = UiSchema.TaggedEnum({ Pressed: {} });

const Sheet = Html.component({ name: 'Sheet', props: Schema.Struct({ label: Schema.String, from: Schema.String, to: Schema.String, outlives: Schema.Boolean }), model: Schema.Struct({ pressed: Schema.Boolean }), message: Message }).make({
    init: () => ({ pressed: false }),
    update: { Pressed: ($) => $.evolve({ pressed: true }) },
    view: (h, { pressed }) => h.div.children(h.button.style({ inlineSize: '80px', blockSize: '40px' }).on('click', Message.Pressed()).children(h.props.label), h.p.attr('style', pressed ? h.props.to : h.props.from).children('Plan'), h.props.outlives ? h.p.onMount(Outlives()).children('Section') : undefined),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { state: 'a sound component', props: {}, faults: [] },
    { state: 'a button without a name', props: { label: '' }, faults: ['button-name: button'] },
    { state: 'a width that animates', props: { from: 'width: 100px; transition: width 1s', to: 'width: 300px; transition: width 1s' }, faults: ['lays out each frame: width'] },
    { state: 'travel that ignores a wish for less motion', props: { from: 'translate: 0px; transition: translate 1s', to: 'translate: 200px; transition: translate 1s' }, faults: ['travels under reduced motion: translate'] },
    { state: 'a listener that outlives its component', props: { outlives: true }, faults: ['leaves a listener behind'] },
])(
    'answers $faults for $state',
    Effect.fnUntraced(function* ({ props, faults }) {
        const { sheet } = Case.make(Sheet, { sheet: { props: { label: 'Move', from: '', to: '', outlives: false, ...props } } });
        assert.deepStrictEqual(yield* NamedStates.faults(sheet), faults);
    }),
);
