import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Overflow } from '@rasm/web-ui/overflow';
import { Array, Effect, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import '@rasm/web-ui/styles/ui.css';

// --- [FIXTURES] ------------------------------------------------------------------------

const Row = Html.component({ name: 'Row', props: Schema.Struct({ options: Overflow.Options }), model: Schema.Null, message: Overflow.Message }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div
            .style({ display: 'flex', gap: '10px' })
            .onMount(Overflow(h.props.options))
            .children(
                Array.makeBy(5, (index) => h.span.key(`${index}`).style({ flex: 'none', width: '100px' }).children(`${index}`)),
                h.button.attr('data-overflow-more', '').style({ flex: 'none', width: '50px' }).children('More'),
            ),
});

const attachRow = Effect.fnUntraced(function* (options: Parameters<typeof Overflow>[0], width: number) {
    const container = yield* attachElement('div');
    container.style.width = `${width}px`;
    yield* BrowserHost.mountEffect(Row, { options }, container, { head: false });
    const row = container.querySelector('div');
    assert(row !== null);
    const visibleTexts = () => [...row.children].filter((element) => element.getBoundingClientRect().width > 0).map((element) => element.textContent);
    return { container, row, visibleTexts };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { keep: 'first', visibleTexts: ['0', '1', 'More'] },
    { keep: 'last', visibleTexts: ['3', '4', 'More'] },
    { keep: 'both', visibleTexts: ['0', '4', 'More'] },
] as const)(
    'folds what a row has no room for behind its last button, keeping the $keep, and gives it back with the room',
    Effect.fnUntraced(function* ({ keep, visibleTexts }) {
        const row = yield* attachRow({ keep }, 350);
        yield* Effect.promise(() => expect.poll(row.visibleTexts).toStrictEqual([...visibleTexts]));

        row.container.style.width = '540px';
        yield* Effect.promise(() => expect.poll(row.visibleTexts).toStrictEqual(['0', '1', '2', '3', '4']));
    }),
);

it.live(
    'takes the first layout with room for its content, and another once the room changes',
    Effect.fnUntraced(function* () {
        const { container, row } = yield* attachRow({ layouts: ['row', 'column'] }, 350);
        const layout = () => row.dataset['layout'];
        yield* Effect.promise(() => expect.poll(layout).toBe('column'));

        container.style.width = '700px';
        yield* Effect.promise(() => expect.poll(layout).toBe('row'));
    }),
);

it.live(
    'narrows wrapped lines to the least width that keeps their number',
    Effect.fnUntraced(function* () {
        const { row } = yield* attachRow({ lines: 'balanced' }, 450);
        row.style.flexWrap = 'wrap';

        yield* Effect.promise(() => expect.poll(() => row.getBoundingClientRect().width).toBe(320));
    }),
);
