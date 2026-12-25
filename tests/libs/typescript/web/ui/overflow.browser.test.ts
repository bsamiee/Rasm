import { assert, expect, it, vi } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { Overflow } from '@rasm/web-ui/overflow';
import { Array, Effect, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import '@rasm/web-ui/styles/ui.css';

// --- [VALUES] --------------------------------------------------------------------------

// --- [FIXTURES] ------------------------------------------------------------------------

const Row = Html.component({ name: 'Row', props: Schema.Struct({ options: Overflow.Options }), model: Schema.Null, message: Overflow.Message }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div
            .style({ display: 'flex', gap: '10px', fontFamily: "'Wide digits', sans-serif" })
            .onMount(Overflow(h.props.options))
            .children(
                Array.makeBy(5, (index) => h.span.key(`${index}`).style({ flex: 'none', minWidth: '100px' }).children(`${index}`)),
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

const loadWideDigits = Effect.acquireRelease(
    Effect.promise(() => {
        const font = new FontFace(
            'Wide digits',
            `url(data:font/woff2;base64,d09GMgABAAAAAAEsAAoAAAAAAoQAAADjAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAABmAASAoYOQE2AiQDCAsGAAQgBWwHIBvuAQAeBznZqUk+7OTOE7FG1SKo1rJnZ55CpAElkjMxkoRLRYorH+X+hHl9dktlWowzg1mRrkz8Z8eXtE6ODxpIQBRGEgUegJ6sBRhZIOkOd44ZI3p6O6KNcvcz/owUagDvrXDhMfeHB3LfPwEA+6AhsSMFdpQblBJ4HAZcWEJVegkaKAQKU0ABomL0U7qjczogENTvXOsvi2lmD3NbbOLovHVIDQSjpbMNsu+gBACgZY9BAk0J0AAAUO4ECMsI0EwsS1EzYc9WHc2a882UfYfmd0/q6uQgFfEBGjxHlfaNsFgAAAAA)`,
        );
        document.fonts.add(font);
        return font.load();
    }),
    (font) => Effect.sync(() => document.fonts.delete(font)),
);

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

it.live.each([
    { cause: 'a text of the row changes', grow: (row: HTMLElement) => Effect.sync(() => row.querySelector('span')?.replaceChildren('Sections of the harbour library')) },
    { cause: 'its font arrives late', grow: () => loadWideDigits },
])(
    'takes another layout as $cause, and tells the area below its new height in the frame that shows it',
    Effect.fnUntraced(function* ({ grow }) {
        const reports = vi.fn<(event: ErrorEvent) => void>();
        const signal = yield* Effect.abortSignal;
        globalThis.addEventListener('error', reports, { signal });
        yield* attachElement('style', { textContent: '[data-layout=column] { flex-wrap: wrap }' });
        const { container, row } = yield* attachRow({ layouts: ['row', 'column'] }, 650);
        Object.assign(container.style, { display: 'flex', flexDirection: 'column', height: '300px' });
        const area = document.createElement('div');
        area.style.flex = '1';
        container.append(area);
        const told = vi.fn<ResizeObserverCallback>();
        const observer = new ResizeObserver(told);
        const height = () => told.mock.lastCall?.[0][0]?.contentRect.height;
        observer.observe(area);
        yield* Effect.promise(() => expect.poll(() => [row.dataset['layout'], height()]).toStrictEqual(['row', area.clientHeight]));

        yield* grow(row);
        yield* Effect.promise(() => expect.poll(() => [row.dataset['layout'], height() === area.clientHeight]).toStrictEqual(['column', true]));
        yield* nextFrame;

        expect(reports).not.toHaveBeenCalled();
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
