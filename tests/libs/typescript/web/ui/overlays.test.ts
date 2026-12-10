import { assert, it } from '@effect/vitest';
import { Dialog } from '@rasm/web-ui/overlay/dialog';
import { Overlay } from '@rasm/web-ui/overlay/host';
import { Popover } from '@rasm/web-ui/overlay/popover';
import { Tooltip } from '@rasm/web-ui/overlay/tooltip';
import { Effect, Fiber, Function, Layer, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Toaster } from 'effect/ui/kit';
import { Locator, TestHost } from 'effect/ui/testing';
import { describe } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const DialogFixture = Html.component({ name: 'DialogFixture', props: Dialog.props, model: Schema.Null, message: Dialog.events, events: Dialog.events }).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => Dialog(h, { props: h.props, onEmit: Function.identity, slots: { body: h.p('Export controls') } }),
});

const PopoverFixture = Html.component({ name: 'PopoverFixture', props: Popover.props, model: Schema.Null, message: Popover.events, events: Popover.events }).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => Popover(h, { props: h.props, onEmit: Function.identity, slots: { trigger: 'Show details', body: h.p('Dimensions') } }),
});

const TooltipFixture = Html.component({ name: 'TooltipFixture', props: Tooltip.props, model: Schema.Null, message: Tooltip.events, events: Tooltip.events }).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => Tooltip(h, { props: h.props, onEmit: Function.identity, slots: { trigger: 'Explain', body: 'Estimated cost' } }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtime = Overlay.layer.pipe(Layer.provideMerge(AtomRegistry.layer), Layer.provideMerge(TestHost.layer()));

describe('dismissible surfaces', () => {
    it.effect(
        'explains refusal accessibly and does not emit dismissal while refused',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(DialogFixture, { open: true, title: 'Export drawing', description: 'A render is in progress', refusal: 'Wait for export' });
            const dialog = HtmlLocator.role('dialog', { name: 'Export drawing' });
            const close = HtmlLocator.role('button', { name: 'Close' });
            yield* play.expect(dialog).toExist();
            yield* play.expect(close).toHaveAttribute('aria-disabled', 'true');
            yield* play.expect(Locator.attr('data-overlay-refusal')).toHaveText('Wait for export');
            yield* play.fire(close, 'click');
            assert.deepStrictEqual(
                play.root.emitted.filter((event) => event._tag === 'RequestedClose'),
                [],
            );
            play.root.setProps({ open: true, title: 'Export drawing', description: 'A render is in progress' });
            yield* play.expect(close).toHaveAttribute('aria-disabled', false);
            yield* play.click(close);
            assert.deepStrictEqual(
                play.root.emitted.filter((event) => event._tag === 'RequestedClose'),
                [{ _tag: 'RequestedClose', reason: 'close-press' }],
            );
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'relays popover trigger presses as controlled open requests',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(PopoverFixture, { open: false, title: 'Details', description: 'Check dimensions' });
            const trigger = Locator.attr('data-overlay-trigger');
            yield* play.expect(trigger).toHaveAttribute('aria-expanded', 'false');
            yield* play.click(trigger);
            assert.deepStrictEqual(
                play.root.emitted.filter((event) => event._tag === 'RequestedOpen'),
                [{ _tag: 'RequestedOpen', reason: 'trigger-press' }],
            );
            yield* play.expect(trigger).toHaveAttribute('aria-expanded', 'false');
            play.root.setProps({ open: true, title: 'Details', description: 'Check dimensions' });
            yield* play.expect(HtmlLocator.role('dialog', { name: 'Details' })).toExist();
            yield* play.expect(Locator.attr('data-overlay-description')).toHaveText('Check dimensions');
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'publishes tooltip activation separately from its controlled visibility',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(TooltipFixture, { open: false, describesTrigger: true });
            yield* play.click(Locator.attr('data-overlay-trigger'));
            assert.deepStrictEqual(
                play.root.emitted.filter((event) => event._tag === 'Pressed'),
                [{ _tag: 'Pressed' }],
            );
            yield* play.expect(HtmlLocator.role('tooltip')).toBeAbsent();
            play.root.setProps({ open: true, describesTrigger: true });
            yield* play.expect(HtmlLocator.role('tooltip')).toExist();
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
        'returns the original position of an enabled choice rather than renumbering disabled entries',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Overlay.Host, {});
            const result = yield* Effect.forkChild(Overlay.Choose.open({ title: 'Sheet', items: [{ label: 'A0', disabled: true }, { label: 'A1' }, { label: 'A2', description: 'Standard detail' }] }));
            yield* Effect.yieldNow;
            yield* play.expect(HtmlLocator.role('dialog', { name: 'Sheet' })).toExist();
            yield* play.expect(HtmlLocator.role('button', { name: 'A0' })).toBeDisabled();
            yield* play.expect(Locator.attr('data-overlay-choice-description')).toHaveText('Standard detail');
            yield* play.click(HtmlLocator.role('button', { name: /^A2/u }));
            assert.deepStrictEqual(yield* Fiber.join(result), Option.some(2));
        }, Effect.provide(runtime)),
    );

    it.effect(
        'dismisses an awaiting chooser through the dismissal boundary as absence, not a numbered answer',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Overlay.Host, {});
            const result = yield* Effect.forkChild(Overlay.Choose.open({ title: 'Sheet', items: [{ label: 'A1' }] }));
            yield* Effect.yieldNow;
            const chooser = HtmlLocator.role('dialog', { name: 'Sheet' });
            yield* play.expect(chooser).toExist();
            yield* Overlay.use((overlay) => overlay.settle(Overlay.Outcome.Dismissed({ id: 0 })));
            assert.deepStrictEqual(yield* Fiber.join(result), Option.none());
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
            yield* Overlay.use((overlay) => overlay.settle(Overlay.Outcome.Dismissed({ id: 27 })));
            assert.isUndefined(first.pollUnsafe());
            assert.isUndefined(second.pollUnsafe());
            yield* play.click(HtmlLocator.role('button', { name: 'B2' }));
            assert.deepStrictEqual(yield* Fiber.join(second), Option.some(1));
            assert.isUndefined(first.pollUnsafe());
            yield* Overlay.use((overlay) => overlay.settle(Overlay.Outcome.Dismissed({ id: 0 })));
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
});
