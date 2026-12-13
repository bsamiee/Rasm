import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, describe, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { assertValidHtml } from '@rasm/testing/web/html';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Choice } from '@rasm/web-ui/form/choice';
import { Field } from '@rasm/web-ui/form/field';
import { browserKeyboardLayout, KeyboardLayout } from '@rasm/web-ui/interaction/keyboard-layout';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Messages } from '@rasm/web-ui/messages';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { Dialog } from '@rasm/web-ui/overlay/dialog';
import { Overlay, overlayLayer } from '@rasm/web-ui/overlay/host';
import { Chunk, Deferred, Effect, Fiber, Layer, Option, Queue, Ref, Schema, Stream } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlServer } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { Toaster } from 'effect/ui/kit';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRIP_ITEMS = ['A', 'B', 'C', 'D', 'E'].map((id) => ({ id, value: id, label: `Tab ${id}` }));

const STRIP_LAYOUT = FocusStrip.Layout.make({
    heroWidth: 160,
    neighborScale: 0.8,
    heroGap: 12,
    outerGap: 8,
    mode: 'spatial-anchor',
    slots: 3,
});

const VIEWPORT_OPTIONS = Viewport.Options.make({
    step: 2,
    wheel: 0.02,
    bounds: { minimum: 0.5, maximum: 4 },
    keys: true,
});

const LIMESTONE_MATERIAL = { id: 4, finish: 'matt' } as const;

const MATERIAL_OPTIONS = [
    { value: LIMESTONE_MATERIAL, label: 'Limestone', description: 'Honed matte finish' },
    { value: { id: 7, finish: 'polished' }, label: 'Marble', disabled: true },
    { value: { id: 9, finish: 'brushed' }, label: 'Steel' },
] as const;

const DOCUMENT_SHELL = '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>UI Browser Suite</title></head><body><!--app-html--></body></html>';

// --- [MODELS] --------------------------------------------------------------------------

const Strip = FocusStrip.of(Schema.String);

const MaterialValue = Schema.Struct({ id: Schema.Int, finish: Schema.String });

const MaterialChoice = Choice.of(MaterialValue);

const FormScopeRef = Html.ref('BrowserFormScope', 'div');

const NotesRef = Html.ref('BrowserNotesTextarea', 'textarea');

const StripHost = Html.component({
    name: 'StripHost',
    props: Schema.Struct({
        locale: Schema.String,
        orientation: Schema.Literals(['horizontal', 'vertical']),
    }),
    model: Schema.Null,
    message: Schema.Never,
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { locale, orientation } = h.props;
        const horizontal = orientation === 'horizontal';
        return Messages.Locale(h, {
            props: { locale: new Intl.Locale(locale) },
            view: (localeAttrs) =>
                h.div.attrs(localeAttrs).children(
                    Strip(h, {
                        props: { items: STRIP_ITEMS, label: 'Open tabs', layout: STRIP_LAYOUT, orientation },
                        view: (p) =>
                            h.div
                                .style({ display: 'flex', alignItems: 'center', gap: '8px' })
                                .children(
                                    p.overflowStart(h.button).children('Previous'),
                                    h.div
                                        .style(horizontal ? { display: 'grid', inlineSize: '640px', blockSize: '140px', flexShrink: '0' } : { display: 'grid', inlineSize: '240px', blockSize: '180px', flexShrink: '0' })
                                        .children(p.root(h.div).children(p.items.map((entry) => p.item(h.div.key(entry.id), entry).children(h.div.style(horizontal ? { width: `${STRIP_LAYOUT.heroWidth}px`, height: '96px' } : { height: '40px' }).children(entry.label))))),
                                    p.overflowEnd(h.button).children('Next'),
                                ),
                    }),
                ),
        });
    },
});

const ViewportHost = Html.component({
    name: 'ViewportHost',
    model: Schema.Null,
    message: Viewport.Events,
    events: Viewport.Events,
}).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) =>
        Viewport(h, {
            props: VIEWPORT_OPTIONS,
            onEmit: { Changed: (event) => event },
            view: (p) =>
                h.div.children(
                    p.frame(h.div.style({ width: '320px', height: '240px' })).children(p.surface(h.div).children(h.div.style({ width: '400px', height: '300px' }).children('Drawing sheet'))),
                    p.toolbar(h.div).children(p.zoomOut(h.button).children('Zoom out'), p.reset(h.button).children('Reset'), p.zoomIn(h.button).children('Zoom in')),
                ),
        }),
});

const FormMessage = UiSchema.TaggedEnum({
    EditedNotes: { value: Schema.String },
    ChangedRadio: { value: MaterialValue },
});

const SelectMessage = UiSchema.TaggedEnum({
    ChangedSelect: { value: MaterialValue },
});

const ShellSurface = Html.component({ name: 'ShellSurface', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => AppShell(h, { props: {}, slots: { header: h.h1('Project'), main: h.p('Drawing contents'), footer: h.p('Copyright') } }),
});

const FormSurface = Html.component({
    name: 'FormSurface',
    model: Schema.Struct({
        notes: Schema.String,
        radioMaterial: Schema.NullOr(MaterialValue),
    }),
    message: FormMessage,
}).make({
    init: ($) => $.set({ notes: 'Initial', radioMaterial: LIMESTONE_MATERIAL }).run(Field.Focus.make({ ref: FormScopeRef, path: ['notes'] })),
    update: {
        EditedNotes: ($, { value }) => $.evolve({ notes: value }),
        ChangedRadio: ($, { value }) => $.evolve({ radioMaterial: value }),
    },
    view: (h, model) =>
        h.div.ref(FormScopeRef).children(
            Field(h, {
                props: {
                    label: 'Project notes',
                    description: 'Shown on sheet header',
                    path: ['notes'],
                    required: true,
                    type: 'textarea',
                    ref: NotesRef,
                    value: model.notes,
                },
                onEmit: { Edited: ({ value }) => FormMessage.EditedNotes({ value }), Left: () => undefined },
            }),
            MaterialChoice(h, {
                key: 'radio-material',
                props: {
                    label: 'Secondary finish',
                    description: 'Backup specification',
                    required: true,
                    control: 'radios',
                    options: MATERIAL_OPTIONS,
                    value: model.radioMaterial,
                },
                onEmit: { Changed: ({ value }) => FormMessage.ChangedRadio({ value }) },
            }),
        ),
});

const SelectSurface = Html.component({
    name: 'SelectSurface',
    model: Schema.Struct({
        selectMaterial: Schema.NullOr(MaterialValue),
    }),
    message: SelectMessage,
}).make({
    init: () => ({ selectMaterial: null }),
    update: {
        ChangedSelect: ($, { value }) => $.evolve({ selectMaterial: value }),
    },
    view: (h, model) =>
        MaterialChoice(h, {
            key: 'select-material',
            props: {
                label: 'Material',
                description: 'Choose surface finish',
                required: true,
                control: 'select',
                options: MATERIAL_OPTIONS,
                value: model.selectMaterial,
                errors: model.selectMaterial === null ? ['Selection required'] : [],
            },
            onEmit: { Changed: ({ value }) => SelectMessage.ChangedSelect({ value }) },
        }),
});

const DialogMessage = UiSchema.TaggedEnum({ SetOpen: { open: Schema.Boolean } });

const OverlaySurface = Html.component({
    name: 'OverlaySurface',
    model: Schema.Struct({ open: Schema.Boolean }),
    message: DialogMessage,
}).make({
    init: () => ({ open: false }),
    update: { SetOpen: ($, { open }) => $.evolve({ open }) },
    view: (h, model) =>
        h.div.children(
            h.button
                .attrs({ type: 'button' })
                .on('click', DialogMessage.SetOpen({ open: true }))
                .children('Open export'),
            Dialog(h, {
                props: { open: model.open, title: 'Export drawing', description: 'Choose output format' },
                onEmit: { RequestedClose: () => DialogMessage.SetOpen({ open: false }), Settled: () => undefined },
                slots: { body: h.p('PDF and SVG packages') },
            }),
            Overlay.Host(h, {}),
        ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const createMainContainer = Effect.acquireRelease(
    Effect.sync(() => {
        const main = document.createElement('main');
        document.body.append(main);
        return main;
    }),
    (main) =>
        Effect.sync(() => {
            main.remove();
        }),
);

const queryHtml = (root: ParentNode, selector: string) => Effect.fromOption(Option.fromNullishOr(root.querySelector(selector)).pipe(Option.filter((node): node is HTMLElement => node instanceof HTMLElement)));

const optionRect = (root: ParentNode, label: string) => {
    const node = root.querySelector(`[role="option"][aria-label="${label}"]`);
    return node instanceof HTMLElement ? node.getBoundingClientRect() : undefined;
};

const nextFrame = Effect.callback<void>((resume) => {
    const id = requestAnimationFrame(() => {
        resume(Effect.void);
    });
    return Effect.sync(() => {
        cancelAnimationFrame(id);
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('focus strip', () => {
    it.live(
        'shifts spatial-anchor geometry and overflow counts',
        Effect.fnUntraced(function* () {
            yield* Effect.promise(() => page.viewport(1024, 720));
            const container = yield* createMainContainer;
            yield* BrowserHost.mountEffect(StripHost, { locale: 'en', orientation: 'horizontal' }, container, { head: false });
            const listbox = yield* queryHtml(container, '[data-focus-strip]');
            const startOverflow = yield* queryHtml(container, '[data-focus-strip-overflow="start"]');
            const endOverflow = yield* queryHtml(container, '[data-focus-strip-overflow="end"]');

            yield* Effect.promise(() =>
                expect
                    .poll(() => {
                        const a = optionRect(container, 'Tab A');
                        const b = optionRect(container, 'Tab B');
                        const c = optionRect(container, 'Tab C');
                        return a !== undefined && b !== undefined && c !== undefined && a.width > b.width && a.left < b.left && b.left < c.left;
                    })
                    .toBe(true),
            );

            assert.strictEqual(listbox.dataset['overflowEnd'], '2');
            assert.isUndefined(listbox.dataset['overflowStart']);
            assert.isTrue(startOverflow.hasAttribute('disabled'));
            assert.isFalse(endOverflow.hasAttribute('disabled'));
            assert.strictEqual(endOverflow.dataset['count'], '2');

            yield* Effect.sync(() => {
                listbox.focus();
            });
            yield* Effect.promise(() => userEvent.keyboard('{End}'));

            yield* Effect.promise(() => expect.poll(() => listbox.dataset['overflowStart']).toBe('2'));
            assert.isUndefined(listbox.dataset['overflowEnd']);
            assert.isFalse(startOverflow.hasAttribute('disabled'));
            assert.isTrue(endOverflow.hasAttribute('disabled'));

            yield* Effect.promise(() =>
                expect
                    .poll(() => {
                        const c = optionRect(container, 'Tab C');
                        const d = optionRect(container, 'Tab D');
                        const e = optionRect(container, 'Tab E');
                        return c !== undefined && d !== undefined && e !== undefined && e.width > d.width && c.left < d.left && d.left < e.left;
                    })
                    .toBe(true),
            );

            yield* Accessibility.assert(container);

            yield* Effect.promise(() => userEvent.click(startOverflow));
            yield* Effect.promise(() => expect.poll(() => listbox.dataset['overflowStart'] === '1' && listbox.dataset['overflowEnd'] === '1').toBe(true));
            assert.strictEqual(container.querySelector('[role="option"][aria-label="Tab B"]')?.getAttribute('aria-selected'), 'true');
        }, Effect.scoped),
    );

    it.live(
        'mirrors horizontal geometry in RTL locale',
        Effect.fnUntraced(function* () {
            yield* Effect.promise(() => page.viewport(1024, 720));
            const container = yield* createMainContainer;
            yield* BrowserHost.mountEffect(StripHost, { locale: 'fa', orientation: 'horizontal' }, container, { head: false });
            const localeNode = yield* queryHtml(container, '[dir="rtl"]');
            const listbox = yield* queryHtml(container, '[data-focus-strip]');

            assert.strictEqual(localeNode.getAttribute('lang'), 'fa');
            yield* Effect.promise(() =>
                expect
                    .poll(() => {
                        const a = optionRect(container, 'Tab A');
                        const b = optionRect(container, 'Tab B');
                        const c = optionRect(container, 'Tab C');
                        return a !== undefined && b !== undefined && c !== undefined && a.left > b.left && b.left > c.left;
                    })
                    .toBe(true),
            );

            yield* Effect.sync(() => {
                listbox.focus();
            });
            yield* Effect.promise(() => userEvent.keyboard('{ArrowLeft}'));
            yield* Effect.promise(() => expect.poll(() => container.querySelector('[role="option"][aria-label="Tab B"]')?.getAttribute('aria-selected')).toBe('true'));
        }, Effect.scoped),
    );

    it.live(
        'arms pointer hover on move and locks on keyboard step',
        Effect.fnUntraced(function* () {
            const container = yield* createMainContainer;
            yield* BrowserHost.mountEffect(StripHost, { locale: 'en', orientation: 'horizontal' }, container, { head: false });
            const listbox = yield* queryHtml(container, '[data-focus-strip]');
            const tabB = yield* queryHtml(container, '[role="option"][aria-label="Tab B"]');
            const tabC = yield* queryHtml(container, '[role="option"][aria-label="Tab C"]');

            yield* Effect.sync(() => {
                tabB.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false }));
                listbox.dispatchEvent(new PointerEvent('pointermove', { clientX: 20, clientY: 20, bubbles: true }));
            });
            yield* nextFrame;
            yield* Effect.sync(() => {
                listbox.dispatchEvent(new PointerEvent('pointermove', { clientX: 20, clientY: 20, bubbles: true }));
            });
            yield* nextFrame;
            yield* Effect.sync(() => {
                tabB.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false }));
            });
            assert.strictEqual(tabB.getAttribute('aria-selected'), 'false');

            yield* Effect.sync(() => {
                listbox.dispatchEvent(new PointerEvent('pointermove', { clientX: 38, clientY: 20, bubbles: true }));
            });
            yield* nextFrame;
            yield* Effect.sync(() => {
                tabB.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false }));
            });
            yield* Effect.promise(() => expect.poll(() => tabB.getAttribute('aria-selected')).toBe('true'));

            yield* Effect.sync(() => {
                listbox.focus();
            });
            yield* Effect.promise(() => userEvent.keyboard('{ArrowLeft}'));
            yield* Effect.promise(() => expect.poll(() => tabB.getAttribute('aria-selected')).toBe('false'));

            yield* Effect.sync(() => {
                tabC.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false }));
            });
            yield* nextFrame;
            assert.strictEqual(tabC.getAttribute('aria-selected'), 'false');
        }, Effect.scoped),
    );

    it.live(
        'positions items vertically under vertical orientation',
        Effect.fnUntraced(function* () {
            const container = yield* createMainContainer;
            yield* BrowserHost.mountEffect(StripHost, { locale: 'en', orientation: 'vertical' }, container, { head: false });
            const listbox = yield* queryHtml(container, '[data-focus-strip][data-orientation="vertical"]');

            yield* Effect.promise(() =>
                expect
                    .poll(() => {
                        const a = optionRect(container, 'Tab A');
                        const b = optionRect(container, 'Tab B');
                        const c = optionRect(container, 'Tab C');
                        return a !== undefined && b !== undefined && c !== undefined && a.top < b.top && b.top < c.top && Math.abs(a.left - b.left) <= 1;
                    })
                    .toBe(true),
            );

            yield* Effect.sync(() => {
                listbox.focus();
            });
            yield* Effect.promise(() => userEvent.keyboard('{ArrowDown}'));
            yield* Effect.promise(() => expect.poll(() => container.querySelector('[role="option"][aria-label="Tab B"]')?.getAttribute('aria-selected')).toBe('true'));
        }, Effect.scoped),
    );
});

describe('keyboard session', () => {
    it.live(
        'resolves live navigator.keyboard entries',
        Effect.fnUntraced(function* () {
            const resolved = yield* KeyboardLayout.use((layout) =>
                Effect.all({
                    map: layout.map,
                    keyA: layout.character('KeyA'),
                    digit1: layout.character('Digit1'),
                    unknown: layout.character('NotAKey'),
                }),
            ).pipe(Effect.provide(browserKeyboardLayout));

            assert.isAbove(resolved.map.size, 0);
            assert.isTrue(Option.exists(resolved.keyA, (ch) => ch.length > 0));
            assert.deepStrictEqual(resolved.digit1, Option.some('1'));
            assert.deepStrictEqual(resolved.unknown, Option.none());
        }, Effect.scoped),
    );
});

describe('viewport', () => {
    it.live(
        'measures real DOM geometry, navigates toolbar, and commits one wheel scale',
        Effect.fnUntraced(function* () {
            yield* Effect.promise(() => page.viewport(1024, 720));
            const container = yield* createMainContainer;
            const emitted = yield* Effect.acquireRelease(Queue.make<typeof Viewport.Events.Type>(), Queue.shutdown);
            yield* BrowserHost.mountEffect(ViewportHost, {}, container, {
                head: false,
                onEmit: (event) => {
                    Queue.offerUnsafe(emitted, event);
                },
            });

            const frame = yield* queryHtml(container, '[data-viewport]');
            const surface = yield* queryHtml(container, '[data-viewport-surface]');
            yield* Effect.promise(() => expect.poll(() => frame.dataset['pannable'] !== undefined).toBe(true));

            const frameRect = frame.getBoundingClientRect();
            assert.approximately(frameRect.width, 320, 1);
            assert.approximately(frameRect.height, 240, 1);

            const zoomOut = page.getByRole('button', { name: 'Zoom out' });
            const reset = page.getByRole('button', { name: 'Reset' });
            const zoomIn = page.getByRole('button', { name: 'Zoom in' });

            const zoomOutButton = yield* Effect.fromOption(Option.liftPredicate(zoomOut.element(), (node): node is HTMLElement => node instanceof HTMLElement));
            yield* Effect.sync(() => {
                zoomOutButton.focus();
            });
            assert.strictEqual(zoomOut.element().getAttribute('tabindex'), '0');
            yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
            yield* Effect.promise(() => expect.poll(() => document.activeElement === reset.element() && reset.element().getAttribute('tabindex') === '0').toBe(true));
            assert.strictEqual(zoomOut.element().getAttribute('tabindex'), '-1');

            yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
            yield* Effect.promise(() => expect.poll(() => document.activeElement === zoomIn.element() && zoomIn.element().getAttribute('tabindex') === '0').toBe(true));

            yield* Effect.promise(() => userEvent.click(zoomIn));
            yield* Effect.promise(() => expect.poll(() => surface.style.transform).toContain('scale(2)'));
            assert.approximately(surface.getBoundingClientRect().width, 800, 2);

            yield* Effect.promise(() => userEvent.click(reset));
            yield* Effect.promise(() => expect.poll(() => surface.style.transform).toContain('scale(1)'));

            yield* Queue.clear(emitted);
            const wheelEvent = new WheelEvent('wheel', {
                ctrlKey: true,
                deltaY: -20,
                deltaMode: 0,
                clientX: frameRect.left + 160,
                clientY: frameRect.top + 120,
                cancelable: true,
                bubbles: true,
            });
            yield* Effect.sync(() => {
                frame.dispatchEvent(wheelEvent);
            });
            assert.isTrue(wheelEvent.defaultPrevented);

            const first = yield* Queue.take(emitted);
            assert.approximately(first.scale, Math.exp(0.4), 1e-2);
            assert.deepStrictEqual(yield* Queue.clear(emitted), []);
            yield* Accessibility.assert(container);
        }, Effect.scoped),
    );

    it.live(
        'resets preview transform on real DOM when a pinch gesture ends at unit scale without emitting',
        Effect.fnUntraced(function* () {
            const container = yield* createMainContainer;
            const node = yield* Effect.sync(() => {
                const target = document.createElement('div');
                target.style.width = '200px';
                target.style.height = '160px';
                container.append(target);
                return target;
            });
            const rect = node.getBoundingClientRect();
            const previews = yield* Ref.make(Chunk.empty<Option.Option<typeof Viewport.Action.Type>>());
            const emitted = yield* Ref.make(Chunk.empty<typeof Viewport.Action.Type>());
            const previewReset = yield* Deferred.make<void>();
            const fiber = yield* Viewport.gestures(node, {
                wheel: 0.02,
                onPreview: (action) => Ref.update(previews, Chunk.append(action)).pipe(Effect.andThen(Option.isNone(action) ? Deferred.succeed(previewReset, undefined) : Effect.void)),
            }).pipe(
                Stream.runForEach((action) => Ref.update(emitted, Chunk.append(action))),
                Effect.forkScoped,
            );
            yield* nextFrame;
            yield* Effect.sync(() => {
                node.dispatchEvent(Object.assign(new Event('gesturestart', { cancelable: true }), { scale: 1, rotation: 0, clientX: rect.left + 50, clientY: rect.top + 30 }));
                node.dispatchEvent(Object.assign(new Event('gesturechange', { cancelable: true }), { scale: 1.5, rotation: 0, clientX: rect.left + 50, clientY: rect.top + 30 }));
            });
            yield* nextFrame;
            yield* Effect.sync(() => {
                node.dispatchEvent(Object.assign(new Event('gestureend', { cancelable: true }), { scale: 1, rotation: 0, clientX: rect.left + 50, clientY: rect.top + 30 }));
            });
            yield* Deferred.await(previewReset);
            yield* Fiber.interrupt(fiber);
            const previewActions = Chunk.toReadonlyArray(yield* Ref.get(previews));
            const [firstPreview] = previewActions;
            assert.isAbove(previewActions.length, 1);
            assert.isTrue(Option.isSome(firstPreview ?? Option.none()));
            assert.isTrue(Option.isNone(previewActions.at(-1) ?? Option.some(Viewport.Action.Reset())));
            assert.deepStrictEqual(Chunk.toReadonlyArray(yield* Ref.get(emitted)), []);
        }, Effect.scoped),
    );
});

describe('overlays and forms', () => {
    it.live(
        'exercises Field textarea, Choice select and radios',
        Effect.fnUntraced(function* () {
            const formContainer = yield* createMainContainer;
            yield* BrowserHost.mountEffect(FormSurface, {}, formContainer, { head: false });
            const textarea = yield* queryHtml(formContainer, 'textarea');

            yield* Effect.promise(() => expect.poll(() => document.activeElement === textarea).toBe(true));
            yield* Accessibility.assert(formContainer);

            yield* Effect.promise(() => userEvent.type(page.getByRole('textbox', { name: 'Project notes' }), ' updated'));
            yield* Effect.promise(() => expect.poll(() => formContainer.querySelector('textarea')?.value).toBe('Initial updated'));

            const radioLimestone = page.getByRole('radio', { name: /Limestone/u });
            const radioSteel = page.getByRole('radio', { name: 'Steel' });
            assert.strictEqual(radioLimestone.element().getAttribute('aria-checked'), 'true');
            assert.isTrue(page.getByRole('radio', { name: 'Marble' }).element().hasAttribute('disabled'));
            yield* Effect.promise(() => userEvent.click(radioSteel));
            yield* Effect.promise(() => expect.poll(() => radioSteel.element().getAttribute('aria-checked')).toBe('true'));
            yield* Accessibility.assert(formContainer);

            const selectContainer = yield* createMainContainer;
            yield* BrowserHost.mountEffect(SelectSurface, {}, selectContainer, { head: false });
            const combobox = page.getByRole('combobox', { name: 'Material' });
            assert.strictEqual(combobox.element().getAttribute('aria-required'), 'true');
            assert.strictEqual(combobox.element().getAttribute('aria-invalid'), 'true');
            yield* Accessibility.assert(selectContainer);

            yield* Effect.promise(() => userEvent.click(combobox));
            yield* Effect.promise(() => expect.poll(() => combobox.element().getAttribute('aria-expanded')).toBe('true'));

            const description = yield* queryHtml(selectContainer, '[role="listbox"] [data-choice-description]');
            const limestone = page.getByRole('option', { name: /Limestone/u });
            assert.strictEqual(description.textContent, 'Honed matte finish');
            assert.strictEqual(limestone.element().getAttribute('aria-describedby'), description.id);
            assert.strictEqual(page.getByRole('option', { name: 'Marble' }).element().getAttribute('aria-disabled'), 'true');
            yield* Accessibility.assert(selectContainer);

            yield* Effect.promise(() => userEvent.click(page.getByRole('option', { name: 'Steel' })));
            yield* Effect.promise(() => expect.poll(() => combobox.element().getAttribute('aria-expanded')).toBe('false'));
            yield* Effect.promise(() => expect.poll(() => combobox.element().getAttribute('aria-invalid')).toBeNull());
            yield* Accessibility.assert(selectContainer);

            const renderedForm = yield* HtmlServer.renderToHtml(FormSurface, {});
            const renderedSelect = yield* HtmlServer.renderToHtml(SelectSurface, {});
            yield* assertValidHtml(HtmlServer.document(DOCUMENT_SHELL, renderedForm));
            yield* assertValidHtml(HtmlServer.document(DOCUMENT_SHELL, renderedSelect));
        }, Effect.scoped),
    );

    it.live(
        'opens and closes Dialog, Overlay.Host, and Toasts',
        Effect.fnUntraced(
            function* () {
                const container = yield* createMainContainer;
                yield* BrowserHost.mountEffect(OverlaySurface, {}, container, { head: false });

                const trigger = page.getByRole('button', { name: 'Open export' });
                yield* Effect.promise(() => userEvent.click(trigger));

                const dialog = page.getByRole('dialog', { name: 'Export drawing' });
                yield* Effect.promise(() => expect.element(dialog).toBeVisible());
                yield* Accessibility.assert(container);

                yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
                yield* Effect.promise(() => expect.element(dialog).not.toBeInTheDocument());
                yield* Effect.promise(() => expect.poll(() => document.activeElement === trigger.element()).toBe(true));

                const confirmed = yield* Effect.forkChild(
                    Overlay.Confirm.open({
                        title: 'Remove sheet?',
                        body: 'This cannot be undone',
                        accept: 'Delete',
                        reject: 'Keep',
                        destructive: true,
                    }),
                );

                const alertDialog = page.getByRole('alertdialog', { name: 'Remove sheet?' });
                yield* Effect.promise(() => expect.element(alertDialog).toBeVisible());
                yield* Accessibility.assert(container);

                yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Delete' })));
                assert.isTrue(yield* Fiber.join(confirmed));
                yield* Effect.promise(() => expect.element(alertDialog).not.toBeInTheDocument());
                yield* Effect.promise(() => expect.poll(() => document.activeElement === trigger.element()).toBe(true));

                const toaster = yield* Toaster;
                yield* toaster.add({ id: 'saved', title: 'Drawing saved', description: 'A-102.pdf' });
                const toastDialog = page.getByRole('dialog', { name: 'Drawing saved' });
                yield* Effect.promise(() => expect.element(toastDialog).toBeVisible());
                yield* Accessibility.assert(container);
                yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Close' })));
                yield* Effect.promise(() => expect.element(toastDialog).not.toBeInTheDocument());

                const rendered = yield* HtmlServer.renderToHtml(OverlaySurface, {});
                yield* assertValidHtml(HtmlServer.document(DOCUMENT_SHELL, rendered));
            },
            Effect.scoped,
            Effect.provide(overlayLayer.pipe(Layer.provideMerge(AtomRegistry.layer))),
        ),
    );

    it.effect(
        'hydrates AppShell, FormSurface, SelectSurface, and OverlaySurface via Ssr.ssr',
        Effect.fnUntraced(
            function* () {
                const shellSsr = yield* Ssr.ssr(ShellSurface, {});
                const formSsr = yield* Ssr.ssr(FormSurface, {});
                const selectSsr = yield* Ssr.ssr(SelectSurface, {});
                const overlaySsr = yield* Ssr.ssr(OverlaySurface, {});
                assert.include(shellSsr.adopted, '/ShellSurface');
                assert.include(formSsr.adopted, '/FormSurface');
                assert.include(selectSsr.adopted, '/SelectSurface');
                assert.include(overlaySsr.adopted, '/OverlaySurface');
            },
            Effect.scoped,
            Effect.provide(overlayLayer.pipe(Layer.provideMerge(AtomRegistry.layer), Layer.provideMerge(TestHost.layer()))),
        ),
    );
});
