import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { decorate } from '@rasm/web-ui/decorate';
import { DateTime, Effect, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { Calendar, Dialog, Slider } from 'effect/ui/kit';

// --- [FIXTURES] ------------------------------------------------------------------------

const page = { name: 'Page', model: Schema.Null, message: Schema.Never } as const;

const Question = decorate(Dialog);

const Level = decorate(Slider);

const Month = decorate(Calendar);

const today = DateTime.makeUnsafe('2026-12-25T00:00:00Z');

const Deletion = Html.component(page).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        Question(h, {
            props: { open: true },
            onEmit: { RequestedClose: () => undefined, RequestedOpen: () => undefined, Settled: () => undefined },
            view: (dialog) => h.div.children(dialog.trigger(decorate(h.button, 'button', { tone: 'danger' })).children('Delete'), dialog.portal(h.div)?.children(dialog.popup(decorate(h.div, 'card', { size: 's' })).children(dialog.title(h.h2).children('Delete?')))),
        }),
});

const Pickers = Html.component(page).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div.children(
            Level(h, { props: { value: 30 }, onEmit: () => undefined, view: (slider) => slider.root(h.div).children(slider.control(h.div).children(slider.track(h.div).children(slider.thumb({ element: h.div, input: h.input.attr('aria-label', 'Level') })))) }),
            Month(h, { props: { value: null, month: today, today }, onEmit: () => undefined, view: (calendar) => calendar.root(h.div).children(calendar.months.map((month, index) => month.grid(h.table.key(`${index}`)))) }),
        ),
});

const makePartFinder = (container: HTMLElement) => (part: string) => {
    const element = container.querySelector<HTMLElement>(`.part-${part}`);
    return { tag: element?.localName, classes: element?.className, dataset: { ...element?.dataset } };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'names each part of a kit component beside the name and look a caller gave the element, and marks the one layer whose exit is awaited',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Deletion, {}, container, { head: false });
        const findPart = makePartFinder(container);

        assert.strictEqual(findPart('Dialog-trigger').classes, 'part-button part-trigger part-Dialog-trigger');
        assert.include(findPart('Dialog-trigger').dataset, { tone: 'danger' });
        assert.strictEqual(findPart('Dialog-popup').classes, 'part-card part-popup part-Dialog-popup');
        assert.include(findPart('Dialog-popup').dataset, { size: 's', presence: '' });
        assert.notProperty(findPart('Dialog-title').dataset, 'presence');
    }),
);

it.effect(
    'reaches a part that takes its elements in a record, and the parts of a record inside a list',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Pickers, {}, container, { head: false });
        const findPart = makePartFinder(container);

        assert.deepStrictEqual(
            ['Slider-thumb', 'Slider-input', 'Calendar-grid'].map((part) => findPart(part).tag),
            ['div', 'input', 'table'],
        );
    }),
);
