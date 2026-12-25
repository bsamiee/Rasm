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
import { Effect, Fiber, Layer, Predicate, Schema, Stream } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Component, Route, Router, UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { BrowserCase } from 'effect/ui/html/testing';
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

const longPdf = await samplePdf({ pages: ['First document', 'Its second page', 'Its third page'] });

const shortPdf = await samplePdf({ pages: ['Second document'] });

const documentPrototype = Effect.map(Pdfjs.open({ url: shortPdf }, 'sample'), (opened) => Reflect.getPrototypeOf(opened)).pipe(Effect.filterOrFail(isDocument), Effect.orDie, Effect.scoped, Effect.provide(AtomRegistry.layer));

const LibraryMessage = UiSchema.TaggedEnum({ Chosen: {}, Toggled: { shown: Schema.Boolean } });

const Library = Html.component({ name: 'Library', model: Schema.Struct({ url: Schema.String, shown: Schema.Boolean }), message: LibraryMessage }).make({
    init: () => ({ url: longPdf, shown: true }),
    update: { Chosen: ($) => $.evolve({ url: shortPdf }), Toggled: ($, { shown }) => $.evolve({ shown }) },
    view: (h, model) => h.div.style({ display: 'flex', blockSize: '600px' }).children(h.button.on('click', LibraryMessage.Chosen()).children('Next document'), model.shown ? PdfReader(h, { props: { source: { url: model.url }, page: 2, mode: PdfReader.Mode.cases.Full.make({}) } }) : undefined),
});

const PageRoute = Route.union({ Document: Route.make('/'), Index: Route.make('/index') });

const RoutedMessage = UiSchema.TaggedEnum({ Navigated: { route: PageRoute } });

const RoutedLibrary = Html.component({ name: 'RoutedLibrary', model: Schema.Struct({ route: PageRoute }), message: RoutedMessage }).make({
    init: () => ({ route: PageRoute.Document() }),
    subscriptions: ({ model }) => [Router.subscription(PageRoute, model.route, (route) => RoutedMessage.Navigated({ route }))],
    update: { Navigated: ($, { route }) => $.set({ route }) },
    view: (h, { route }) => PageRoute.match(route, { Document: () => h.div.style({ display: 'flex', blockSize: '600px' }).children(PdfReader(h, { props: { source: { url: longPdf }, page: 1, mode: PdfReader.Mode.cases.Full.make({}) } })), Index: () => h.h1.children('Index') }),
});

const recordConsole = Effect.sync(() => {
    const lines = new Set<string>();
    const spies = (['error', 'warn'] as const).map((level) =>
        vi.spyOn(console, level).mockImplementation((...parts) => {
            lines.add(parts.join(' '));
        }),
    );
    const recordRejection = ({ reason }: PromiseRejectionEvent) => {
        lines.add(`unhandled ${reason}`);
    };
    globalThis.addEventListener('unhandledrejection', recordRejection);
    onTestFinished(() => {
        spies.forEach((spy) => {
            spy.mockRestore();
        });
        globalThis.removeEventListener('unhandledrejection', recordRejection);
    });
    return lines;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'answers the toolbar while a save runs, says that it runs or failed, and saves at the next press',
    Effect.fnUntraced(function* () {
        const saving = Promise.withResolvers<Uint8Array>();
        const saved = vi.spyOn(yield* documentPrototype, 'getData').mockReturnValueOnce(saving.promise);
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
        const pressFind = (key: string) =>
            ['keydown', 'keyup'].forEach((type) => {
                region.element().dispatchEvent(new KeyboardEvent(type, { key, code: 'KeyF', ctrlKey: mod === 'Control', metaKey: mod === 'Meta', bubbles: true, cancelable: true }));
            });
        yield* Effect.sync(() => region.element().focus());

        yield* act(() =>
            expect
                .poll(() => {
                    pressFind('ب');
                    return document.activeElement;
                })
                .toBeInstanceOf(HTMLInputElement),
        );
        yield* act(() => userEvent.keyboard('section'));
        yield* sees('1 of 1');
        yield* act(() => region.click());
        yield* Effect.sync(() => pressFind('f'));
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
        const statusTexts = new Set<string>();
        const status = container.querySelector('search output');
        const observer = new MutationObserver(() => {
            statusTexts.add(status?.textContent ?? '');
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

        assert.include([...statusTexts], 'Searching…');
        assert.isEmpty([...statusTexts].filter((text) => text.startsWith('0')));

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
        const seesPage = (current: string) => act(() => expect.element(field).toHaveAttribute('aria-valuenow', current));
        yield* act(() => field.click());
        yield* act(() => userEvent.keyboard('a-3{Enter}'));
        yield* seesPage('3');
        yield* enter('2');
        yield* seesPage('2');
        yield* enter('۱');
        yield* seesPage('1');

        yield* enter('9');
        yield* sees('No such page');
        yield* act(() => expect.element(field).toHaveAttribute('aria-invalid', 'true'));
        yield* act(() => userEvent.keyboard('{Escape}'));
        yield* act(() => expect.element(field).toHaveValue('A-1'));
        yield* act(() => expect.element(field).toHaveFocus());
    }),
);

it.live(
    'stays at its page when Enter follows no typing, where every page has one label',
    Effect.fnUntraced(function* () {
        yield* open(PdfReaderCases.repeated);
        yield* act(() => field.click());
        yield* act(() => userEvent.keyboard('{ArrowUp}'));
        yield* act(() => expect.element(field).toHaveAttribute('aria-valuenow', '2'));

        yield* act(() => userEvent.keyboard('{Enter}'));
        yield* act(() => button('Zoom out').click());
        yield* act(() => expect.element(button('Fit page')).toHaveAttribute('aria-pressed', 'false'));

        assert.strictEqual(field.element().getAttribute('aria-valuenow'), '2');
    }),
);

it.live(
    'opens the document again with text to select once its preview becomes full',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        container.style.cssText = style;
        const root = yield* BrowserCase.mount(PdfReaderCases.preview, container);
        yield* act(() => expect.poll(() => container.querySelector('.page canvas')).toBeInstanceOf(HTMLCanvasElement));
        assert.isNull(container.querySelector('.textLayer'));

        root.send({ _tag: 'Expanded' });

        yield* sees('Wall section');
        yield* act(() => expect.element(button('Zoom in')).toBeVisible());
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
    'shows another document when it is given one, at its last page where it has fewer',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Component.provide(Library, AtomRegistry.layer), {}, container, { head: false });
        yield* sees('Its second page');
        yield* act(() => button('Next document').click());
        yield* sees('Second document');
        yield* act(() => expect.element(field).toHaveAttribute('aria-valuenow', '1'));
    }),
);

it.live(
    'answers its toolbar after the reader goes to another page and back',
    Effect.fnUntraced(
        function* () {
            const container = yield* attachElement('main');
            yield* BrowserHost.mountEffect(RoutedLibrary, {}, container, { head: false });
            const { navigate, back } = yield* Router.Router;
            yield* sees('First document');
            yield* navigate(PageRoute.Index.href());
            yield* sees('Index');
            yield* back;

            yield* enter('3');
            yield* act(() => expect.element(field).toHaveAttribute('aria-valuenow', '3'));
        },
        Effect.provide(Layer.merge(Router.memory({ routes: PageRoute }), AtomRegistry.layer)),
    ),
);

it.live(
    'says nothing when it is closed at any step of its start',
    Effect.fnUntraced(function* () {
        const consoleLines = yield* recordConsole;
        const received = new EventTarget();
        const original = globalThis.Worker;
        vi.stubGlobal(
            'Worker',
            class extends original {
                constructor(url: string | URL, options?: WorkerOptions) {
                    super(url, options);
                    this.addEventListener('message', () => {
                        received.dispatchEvent(new Event('step'));
                    });
                }
            },
        );
        onTestFinished(() => {
            vi.unstubAllGlobals();
        });
        const container = yield* attachElement('main');
        const root = yield* BrowserHost.mountEffect(Component.provide(Library, AtomRegistry.layer), {}, container, { head: false });
        yield* sees('Its third page');
        const close = Effect.andThen(
            Effect.sync(() => root.send(LibraryMessage.Toggled({ shown: false }))),
            Effect.sleep('60 millis'),
        );
        yield* close;

        const closeAt = Effect.fnUntraced(function* (step: number) {
            const closed = yield* Stream.fromEventListener(received, 'step').pipe(
                Stream.take(step),
                Stream.runDrain,
                Effect.andThen(Effect.sync(() => root.send(LibraryMessage.Toggled({ shown: false })))),
                Effect.as(true),
                Effect.timeoutOrElse({ duration: '2 seconds', orElse: () => Effect.succeed(false) }),
                Effect.forkChild({ startImmediately: true }),
            );
            root.send(LibraryMessage.Toggled({ shown: true }));
            const hasReached = yield* Fiber.join(closed);
            yield* close;
            return hasReached;
        });
        const steps = yield* Stream.range(1, 200).pipe(
            Stream.mapEffect(closeAt),
            Stream.takeWhile((hasReached) => hasReached),
            Stream.runCount,
        );

        assert.isAbove(steps, 5);
        assert.deepStrictEqual([...consoleLines], []);
    }),
);

it.live(
    'starts at the page asked for once it is shown, and says nothing while it is not',
    Effect.fnUntraced(function* () {
        const consoleLines = yield* recordConsole;
        const container = yield* attachElement('main', { hidden: true });
        yield* BrowserHost.mountEffect(Component.provide(Library, AtomRegistry.layer), {}, container, { head: false });
        yield* act(() => expect.poll(() => container.querySelectorAll('.page').length).toBe(3));
        yield* Effect.sync(() => Object.assign(container, { hidden: false }));

        yield* act(() => expect.element(field).toHaveAttribute('aria-valuenow', '2'));
        yield* sees('Its second page');
        assert.deepStrictEqual([...consoleLines], []);
    }),
);
