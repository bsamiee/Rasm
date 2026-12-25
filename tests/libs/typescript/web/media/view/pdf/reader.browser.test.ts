import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import 'pdfjs-dist/web/pdf_viewer.css';
import '@rasm/web-media/view/pdf/reader.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Pdfjs } from '@rasm/web-media/view/pdf/pdfjs';
import { PdfReader } from '@rasm/web-media/view/pdf/reader';
import { Effect, Predicate, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Component, UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import type { PDFDocumentProxy } from 'pdfjs-dist';
import { onTestFinished, vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { samplePdf } from '#/sample-pdf.browser';
import { PdfReaderCases } from '#/view/pdf/reader.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const style = 'display: flex; inline-size: 800px; block-size: 600px;';

const region = page.getByRole('region', { name: 'Document' });
const query = page.getByRole('textbox', { name: 'Find' });
const field = page.getByRole('spinbutton', { name: 'Page', exact: false });
const button = (name: string) => page.getByRole('button', { name, exact: true });

const act = (run: () => Promise<unknown>) => Effect.promise(run);
const sees = (text: string) => act(() => expect.element(page.getByText(text, { exact: true })).toBeVisible());

const open = (state: Parameters<typeof openCase>[0]) => openCase(state, { style }).pipe(Effect.tap(() => act(() => expect.element(button('Zoom in')).toBeVisible())));

const enter = (text: string) => act(() => userEvent.fill(field, text).then(() => userEvent.keyboard('{Enter}')));

const isDocument = (value: object | null): value is PDFDocumentProxy => Predicate.hasProperty(value, 'getData');

const documents = Effect.map(Pdfjs.open({ url: samplePdf({ pages: ['Any'] }) }, 'sample'), (opened) => Reflect.getPrototypeOf(opened)).pipe(Effect.filterOrFail(isDocument), Effect.orDie, Effect.scoped, Effect.provide(AtomRegistry.layer));

const Library = Html.component({ name: 'Library', model: Schema.Struct({ url: Schema.String }), message: UiSchema.TaggedEnum({ Chosen: {} }) }).make({
    init: () => ({ url: samplePdf({ pages: ['First document'] }) }),
    update: { Chosen: ($) => $.evolve({ url: samplePdf({ pages: ['Second document'] }) }) },
    view: (h, { url }) => h.div.style({ display: 'flex', blockSize: '600px' }).children(h.button.on('click', { _tag: 'Chosen' }).children('Next document'), PdfReader(h, { props: { source: { url }, page: 1, mode: PdfReader.Mode.cases.Full.make({}) } })),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'answers the toolbar while a save runs, says that it runs or failed, and saves at the next press',
    Effect.fnUntraced(function* () {
        const saving = Promise.withResolvers<Uint8Array>();
        const saved = vi.spyOn(yield* documents, 'getData').mockReturnValueOnce(saving.promise);
        const names = new Set<string>();
        const clicked = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(function click(this: HTMLAnchorElement) {
            names.add(this.download);
        });
        onTestFinished(() => {
            saved.mockRestore();
            clicked.mockRestore();
        });
        yield* open(PdfReaderCases.open);

        yield* act(() => button('Download').click());
        yield* act(() => expect.element(button('Download')).toHaveAttribute('aria-busy', 'true'));
        yield* act(() => button('Fit width').click());
        yield* act(() => expect.element(button('Fit width')).toHaveAttribute('aria-pressed', 'true'));
        saving.reject(new Error('The worker was lost'));
        yield* sees('Download failed');

        yield* act(() => button('Download').click());
        yield* act(() => expect.poll(() => [...names]).toStrictEqual(['document.pdf']));
        yield* act(() => expect.element(page.getByText('Download failed')).not.toBeInTheDocument());

        expect(saved).toHaveBeenCalledTimes(2);
    }),
);

it.live(
    'opens its search by the key of F under any layout, and takes the field and its text at each further press',
    Effect.fnUntraced(function* () {
        const { mod } = yield* open(PdfReaderCases.open);
        const strike = (key: string) =>
            ['keydown', 'keyup'].forEach((type) => {
                region.element().dispatchEvent(new KeyboardEvent(type, { key, code: 'KeyF', ctrlKey: mod === 'Control', metaKey: mod === 'Meta', bubbles: true, cancelable: true }));
            });
        yield* Effect.sync(() => region.element().focus());

        yield* act(() =>
            expect
                .poll(() => {
                    strike('ب');
                    return document.activeElement;
                })
                .toBeInstanceOf(HTMLInputElement),
        );
        yield* act(() => userEvent.keyboard('section'));
        yield* sees('1 of 1');
        yield* act(() => region.click());
        yield* Effect.sync(() => strike('f'));
        yield* act(() => expect.element(query).toHaveFocus());
        yield* act(() => expect.poll(() => getSelection()?.toString()).toBe('section'));
        yield* act(() => userEvent.keyboard('schedule'));

        yield* act(() => expect.element(query).toHaveValue('schedule'));
        yield* act(() => userEvent.keyboard('{Escape}'));
        yield* act(() => expect.element(query).toHaveValue(''));
        yield* act(() => userEvent.keyboard('{Escape}'));
        yield* act(() => expect.element(query).not.toBeInTheDocument());
        yield* act(() => expect.element(region).toHaveFocus());
    }),
);

it.live(
    'tells a search that runs from one without a match, and narrows it to case and whole words',
    Effect.fnUntraced(function* () {
        const { container } = yield* open(PdfReaderCases.open);
        yield* act(() => button('Find').click());
        const told = new Set<string>();
        const status = container.querySelector('search output');
        const observer = new MutationObserver(() => {
            told.add(status?.textContent ?? '');
        });
        observer.observe(container, { subtree: true, childList: true, characterData: true });
        onTestFinished(() => {
            observer.disconnect();
        });

        yield* act(() => userEvent.fill(query, 'zinc'));
        yield* sees('No results');
        yield* act(() => userEvent.fill(query, 'Wall'));
        yield* sees('1 of 4');
        yield* act(() => button('Whole word').click());
        yield* sees('1 of 2');
        yield* act(() => button('Match case').click());
        yield* sees('1 of 1');

        assert.include([...told], 'Searching…');
        assert.isEmpty([...told].filter((text) => text.startsWith('0')));

        expect(yield* act(() => scanAccessibility(container, { exclude: ['.textLayer'] }))).toStrictEqual([]);
    }),
);

it.live.each([
    { typed: 'کتاب', of: 'a Persian keyboard, in a text of Arabic letters' },
    { typed: 'كتاب', of: 'an Arabic keyboard' },
    { typed: '12', of: 'a Latin keyboard, in a text of Arabic digits' },
    { typed: '۱۲', of: 'a Persian keyboard, in a text of Arabic digits' },
])(
    'finds $typed, typed on $of',
    Effect.fnUntraced(function* ({ typed }) {
        yield* open(PdfReaderCases.scripts);
        yield* act(() => button('Find').click());
        yield* act(() => userEvent.fill(query, typed));
        yield* sees('1 of 1');
    }),
);

it.live(
    'goes to a page by its label, its place or digits of any script, and says when there is none',
    Effect.fnUntraced(function* () {
        yield* open(PdfReaderCases.open);
        const at = (current: string) => act(() => expect.element(field).toHaveAttribute('aria-valuenow', current));
        yield* act(() => field.click());
        yield* act(() => userEvent.keyboard('a-3{Enter}'));
        yield* at('3');
        yield* enter('2');
        yield* at('2');
        yield* enter('۱');
        yield* at('1');

        yield* enter('9');
        yield* sees('No such page');
        yield* act(() => expect.element(field).toHaveAttribute('aria-invalid', 'true'));
        yield* act(() => userEvent.keyboard('{Escape}'));
        yield* act(() => expect.element(field).toHaveValue('A-1'));
        yield* act(() => expect.element(field).toHaveFocus());
    }),
);

it.live(
    'asks for a password again after a wrong one, and answers its toolbar once open',
    Effect.fnUntraced(function* () {
        yield* openCase(PdfReaderCases.locked, { style });
        const password = page.getByLabelText('Password*', { exact: true });
        const submit = (text: string) => act(() => userEvent.fill(password, text).then(() => button('Open').click()));
        yield* submit('quay');
        yield* sees('Incorrect password');
        yield* submit('harbour');
        yield* sees('Sealed sheet');
        yield* act(() => button('Fit width').click());
        yield* act(() => expect.element(button('Fit width')).toHaveAttribute('aria-pressed', 'true'));
    }),
);

it.live(
    'folds what a narrow place has no room for into a menu, which turns the page and holds what is on',
    Effect.fnUntraced(function* () {
        yield* openCase(PdfReaderCases.open, { style: 'display: flex; inline-size: 420px; block-size: 600px;' });
        yield* act(() => expect.element(button('Rotate')).not.toBeInTheDocument());
        yield* act(() => button('Actions').click());
        yield* act(() => page.getByRole('menuitemcheckbox', { name: 'Pan' }).click());
        yield* act(() => button('Actions').click());

        yield* act(() => expect.element(page.getByRole('menuitemcheckbox', { name: 'Pan' })).toHaveAttribute('aria-checked', 'true'));
        yield* act(() => expect.element(button('Zoom in')).toBeInTheDocument());
    }),
);

it.live(
    'shows another document when it is given one',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Component.provide(Library, AtomRegistry.layer), {}, container, { head: false });
        yield* sees('First document');
        yield* act(() => button('Next document').click());
        yield* sees('Second document');
    }),
);
