import { assert, it } from '@effect/vitest';
import { assertValidHtml } from '@rasm/testing/web/html';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Overlay } from '@rasm/web-ui/overlay/host';
import { Effect, Fiber, Function, Layer, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Html, HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Toaster } from 'effect/ui/kit';
import { Locator, Story, TestHost } from 'effect/ui/testing';
import { describe } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const DialogFixture = Html.component({ name: 'DialogFixture', props: OverlayDialog.props, model: Schema.Null, message: OverlayDialog.events, events: OverlayDialog.events }).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => OverlayDialog(h, { props: h.props, onEmit: Function.identity, slots: { body: h.p('Export controls') } }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtime = Overlay.make.pipe(Layer.effectContext, Layer.merge(Toaster.layer), Layer.provideMerge(AtomRegistry.layer), Layer.provideMerge(TestHost.layer()));

describe('dismissible surfaces', () => {
    it.effect(
        'explains refusal accessibly, marks presentation and surface, and does not emit dismissal while refused',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(DialogFixture, { open: true, title: 'Export drawing', description: 'A render is in progress', refusal: 'Wait for export', presentation: 'sheet', surface: 'glass' });
            const dialog = HtmlLocator.role('dialog', { name: 'Export drawing' });
            const close = HtmlLocator.role('button', { name: 'Close' });
            yield* play.expect(dialog).toHaveAttributes({ 'data-overlay-presentation': 'sheet', 'data-surface': 'glass' });
            yield* play.expect(close).toHaveAttribute('aria-disabled', 'true');
            yield* play.expect(Locator.attr('data-overlay-refusal')).toHaveText('Wait for export');
            yield* play.fire(close, 'click');
            yield* play.expectIgnored();
            assert.deepStrictEqual(
                play.root.emitted.filter((event) => event._tag === 'RequestedClose'),
                [],
            );
            play.root.setProps({ open: true, title: 'Export drawing', description: 'A render is in progress' });
            yield* play.expect(close).toHaveAttribute('aria-disabled', false);
            yield* play.expect(Locator.attr('data-overlay-refusal')).toBeAbsent();
            yield* play.click(close);
            assert.deepStrictEqual(
                play.root.emitted.filter((event) => event._tag === 'RequestedClose'),
                [{ _tag: 'RequestedClose', reason: 'close-press' }],
            );
        }, Effect.provide(TestHost.layer())),
    );

    it.live(
        'server-renders DialogFixture into valid HTML and explores event passthrough to closure',
        Effect.fnUntraced(function* () {
            const rendered = yield* HtmlServer.renderToHtml(DialogFixture, { open: false, title: 'Export drawing', description: 'Choose output format' });
            yield* assertValidHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Dialog</title></head><body><!--app-html--></body></html>', rendered));
            const explored = Story.explore(
                DialogFixture,
                { open: true, title: 'Export drawing' },
                {
                    messages: [
                        { _tag: 'RequestedClose', reason: 'close-press' },
                        { _tag: 'Settled', open: false },
                        { _tag: 'Settled', open: true },
                    ],
                    depth: 3,
                },
            );
            assert.isTrue(explored.closed);
            assert.strictEqual(explored.states, 1);
        }, Effect.provide(TestHost.layer())),
    );
});

describe('awaited overlay requests', () => {
    it.effect.each([
        { action: 'Delete', expected: true },
        { action: 'Keep', expected: false },
    ])(
        'returns $expected for $action and removes the finished confirmation',
        Effect.fnUntraced(function* ({ action, expected }) {
            const play = yield* HtmlPlay.make(Overlay.Host, {});
            const result = yield* Effect.forkChild(Overlay.Confirm.open({ title: 'Remove project?', body: 'This cannot be undone', accept: 'Delete', reject: 'Keep', destructive: true }));
            yield* Effect.yieldNow;
            yield* play.expect(HtmlLocator.role('alertdialog', { name: 'Remove project?' })).toExist();
            yield* play.expect(HtmlLocator.role('button', { name: 'Keep' })).toHaveAttribute('autofocus', '');
            assert.isUndefined(result.pollUnsafe());
            yield* play.click(HtmlLocator.role('button', { name: action }));
            assert.deepStrictEqual(yield* Fiber.join(result), expected);
            yield* TestHost.settle;
            yield* play.expect(HtmlLocator.role('alertdialog')).toBeAbsent();
        }, Effect.provide(runtime)),
    );

    it.effect(
        'keeps a required prompt open until validation succeeds and returns its actual edited text',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Overlay.Host, {});
            const result = yield* Effect.forkChild(Overlay.Prompt.open({ title: 'Name drawing', label: 'Drawing name', submit: 'Save', reject: 'Cancel', required: 'Enter a name' }));
            yield* Effect.yieldNow;
            const input = HtmlLocator.role('textbox', { name: 'Drawing name' });
            yield* play.expect(input).toHaveValue('');
            yield* play.click(HtmlLocator.role('button', { name: 'Save' }));
            yield* play.expect(HtmlLocator.role('alert')).toHaveText('Enter a name');
            yield* play.expect(input).toHaveAttribute('aria-invalid', 'true');
            assert.isUndefined(result.pollUnsafe());
            yield* play.type(input, 'Plan A-102');
            yield* play.click(HtmlLocator.role('button', { name: 'Save' }));
            assert.deepStrictEqual(yield* Fiber.join(result), Option.some('Plan A-102'));
        }, Effect.provide(runtime)),
    );

    it.effect(
        'tolerates invalid prompt regex patterns and removes overlay stack entries on interruption',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Overlay.Host, {});
            const invalidPattern = yield* Effect.forkChild(Overlay.Prompt.open({ title: 'Tag', label: 'Tag', submit: 'Save', reject: 'Cancel', pattern: { source: '[unclosed', message: 'Bad regex' } }));
            yield* Effect.yieldNow;
            yield* play.expect(HtmlLocator.role('dialog', { name: 'Tag' })).toExist();
            yield* Fiber.interrupt(invalidPattern);
            yield* TestHost.settle;
            yield* play.expect(HtmlLocator.role('dialog', { name: 'Tag' })).toBeAbsent();
        }, Effect.provide(runtime)),
    );

    it.effect(
        'returns the original position of an enabled choice rather than renumbering disabled entries',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Overlay.Host, {});
            const result = yield* Effect.forkChild(Overlay.Choose.open({ title: 'Sheet', items: [{ label: 'A0', disabled: true }, { label: 'A1' }, { label: 'A2', description: 'Standard detail' }] }));
            yield* Effect.yieldNow;
            yield* play.expect(HtmlLocator.role('dialog', { name: 'Sheet' })).toExist();
            yield* play.expect(HtmlLocator.role('button', { name: 'A0' })).toBeDisabled();
            yield* play.expect(HtmlLocator.role('button', { name: 'A0' })).toHaveAttribute('autofocus', false);
            yield* play.expect(HtmlLocator.role('button', { name: 'A1' })).toHaveAttribute('autofocus', '');
            yield* play.expect(Locator.attr('data-overlay-choice-description')).toHaveText('Standard detail');
            yield* play.click(HtmlLocator.role('button', { name: /^A2/v }));
            assert.deepStrictEqual(yield* Fiber.join(result), Option.some(2));
        }, Effect.provide(runtime)),
    );

    it.effect(
        'correlates concurrent replies to exactly their own deferred request',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Overlay.Host, {});
            const first = yield* Effect.forkChild(Overlay.Choose.open({ title: 'First sheet', items: [{ label: 'A1' }] }));
            yield* Effect.yieldNow;
            const second = yield* Effect.forkChild(Overlay.Choose.open({ title: 'Second sheet', items: [{ label: 'B1' }, { label: 'B2' }] }));
            yield* Effect.yieldNow;
            yield* play.expect(HtmlLocator.role('dialog', { name: 'Second sheet' })).toExist();
            yield* Overlay.use((overlay) => overlay.resolve(Overlay.Outcome.Dismissed({ id: 27 })));
            assert.isUndefined(first.pollUnsafe());
            assert.isUndefined(second.pollUnsafe());
            yield* play.click(HtmlLocator.role('button', { name: 'B2' }));
            assert.deepStrictEqual(yield* Fiber.join(second), Option.some(1));
            assert.isUndefined(first.pollUnsafe());
            yield* Overlay.use((overlay) => overlay.resolve(Overlay.Outcome.Dismissed({ id: 0 })));
            assert.deepStrictEqual(yield* Fiber.join(first), Option.none());
        }, Effect.provide(runtime)),
    );

    it.effect(
        'relays a posted toast and closes it from the overlay viewport',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Overlay.Host, {});
            const toaster = yield* Toaster;
            yield* toaster.add({ id: 'save', title: 'Drawing saved', description: 'A-102.pdf' });
            yield* play.expect(Locator.text('Drawing saved')).toExist();
            yield* play.expect(Locator.text('A-102.pdf')).toExist();
            yield* play.click(HtmlLocator.role('button', { name: 'Close' }));
            yield* play.expect(HtmlLocator.role('dialog', { name: 'Drawing saved' })).toHaveAttribute('data-ending-style', '');
        }, Effect.provide(runtime)),
    );

    it.live(
        'server-renders Overlay.Host into valid HTML',
        Effect.fnUntraced(function* () {
            const rendered = yield* HtmlServer.renderToHtml(Overlay.Host, {});
            yield* assertValidHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Overlay</title></head><body><!--app-html--></body></html>', rendered));
        }, Effect.provide(runtime)),
    );
});
