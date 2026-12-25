import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Carousel } from '@rasm/web-ui/interaction/carousel';
import { Array, Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Moved: { index: Schema.Int } });

const Sheets = Html.component({ name: 'Sheets', model: Schema.Struct({ moves: Schema.Array(Schema.Int) }), message: Message }).make({
    init: () => ({ moves: [0] }),
    update: { Moved: ($, { index }) => $.evolve({ moves: (held) => [...held, index] }) },
    view: (h, model) =>
        Carousel(h, {
            props: { count: 10, selected: model.moves.at(-1) ?? 0 },
            onEmit: { Moved: ({ index }) => Message.Moved({ index }) },
            view: (p) =>
                p
                    .root(h.section.style({ inlineSize: '320px' }))
                    .children(
                        h.button.on('click', Message.Moved({ index: 9 })).children('Show sheet 10'),
                        h.output.attr('aria-label', 'Moves').children(model.moves.join(' ')),
                        p.viewport(h.div).children(Array.range(0, 9).map((index) => p.slide(h.div.key(`${index}`), index).children(h.p.children(`Sheet ${index + 1}`)))),
                    ),
        }),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'arrives at the slide asked for while the slide it leaves drops its picture on the way',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Sheets, {}, container, { head: false });
        const picture = page.getByText('Sheet 1', { exact: true });
        const rested = Effect.callback<void>((resume) => {
            document.addEventListener('scrollend', () => resume(Effect.void), { capture: true, once: true });
        });

        yield* Effect.all(
            [
                rested,
                Effect.promise(async () => {
                    await userEvent.click(page.getByRole('button', { name: 'Show sheet 10' }));

                    await expect.poll(() => container.querySelector('[data-carousel-viewport]')?.scrollLeft, { interval: 5 }).toBeGreaterThan(0);

                    picture.element().remove();
                }),
            ],
            { concurrency: 'unbounded' },
        );

        yield* Effect.promise(() => expect.element(page.getByText('Sheet 10', { exact: true })).toBeInViewport());
        yield* Effect.promise(() => expect.element(page.getByRole('status', { name: 'Moves' })).toHaveTextContent('0 9'));
    }),
);
