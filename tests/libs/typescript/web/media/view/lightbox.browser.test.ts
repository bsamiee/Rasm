import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import '@rasm/web-media/view/picture.css';
import '@rasm/web-media/view/lightbox.css';
import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Alt } from '@rasm/web-media/view/alt';
import { Lightbox } from '@rasm/web-media/view/lightbox';
import { Picture } from '@rasm/web-media/view/picture';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Moved: { index: Schema.Int }, Closed: {} });

const Slideshow = Html.component({ name: 'Slideshow', model: Schema.Struct({ index: Schema.Int, open: Schema.Boolean }), message: Message }).make({
    init: () => ({ index: 0, open: true }),
    update: { Moved: ($, { index }) => $.evolve({ index }), Closed: ($) => $.evolve({ open: false }) },
    view: (h, { index, open }) => Lightbox(h, { props: { items: [still('Courtyard facade'), still('South elevation')], index, open, label: 'Project gallery' }, onEmit: { Moved: (event) => Message.Moved(event), Closed: () => Message.Closed() } }),
});

const still = (text: string) =>
    Picture.Still.make({ image: { mime: 'image/svg+xml', width: 240, height: 160 }, src: `data:image/svg+xml,${encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="240" height="160"><rect width="240" height="160" fill="teal"/></svg>')}`, sources: [], alt: Alt.cases.Described.make({ text }) });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'opens an accessible dialog that arrow keys and filmstrip clicks move through and Escape closes',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* attachElement('style', { textContent: '[data-media-lightbox] { inline-size: 800px; block-size: 520px; }' });
        yield* BrowserHost.mountEffect(Slideshow, {}, container, { head: false });
        const dialog = page.getByRole('dialog', { name: 'Project gallery' });
        const position = page.getByRole('status');
        yield* Effect.promise(() => expect.element(dialog).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('listbox', { name: 'Filmstrip' })).toBeVisible());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        const stage = container.querySelector<HTMLElement>('[data-media-lightbox-stage]');
        yield* Effect.promise(() => expect.element(stage).toHaveFocus());
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* Effect.promise(() => expect.element(position).toHaveTextContent('2 of 2'));
        yield* Effect.promise(() => userEvent.click(page.getByRole('option', { name: 'Courtyard facade' })));
        yield* Effect.promise(() => expect.element(position).toHaveTextContent('1 of 2'));
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* Effect.promise(() => expect.element(dialog).not.toBeInTheDocument());
    }),
);
