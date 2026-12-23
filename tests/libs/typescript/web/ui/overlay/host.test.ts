import { assert, it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Overlay, OverlayChoose, OverlayConfirm, OverlayPrompt } from '@rasm/web-ui/overlay/host';
import { Effect, Fiber, Layer, Option } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Toaster } from 'effect/ui/kit';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const runtime = Overlay.make.pipe(Layer.effectContext, Layer.merge(Toaster.layer), Layer.provideMerge(AtomRegistry.layer), Layer.provideMerge(TestHost.layer()));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { action: 'Delete', expected: true },
    { action: 'Keep', expected: false },
])(
    'returns $expected for $action and removes the finished confirmation',
    Effect.fnUntraced(function* ({ action, expected }) {
        const play = yield* HtmlPlay.make(Overlay.Host, {});
        const result = yield* Effect.forkChild(OverlayConfirm.open({ title: 'Remove project?', body: 'This cannot be undone', accept: 'Delete', reject: 'Keep', destructive: true }));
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
    'keeps a required prompt open until validation succeeds and returns the edited text',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Overlay.Host, {});
        const result = yield* Effect.forkChild(OverlayPrompt.open({ title: 'Name drawing', label: 'Drawing name', submit: 'Save', reject: 'Cancel', required: 'Enter a name' }));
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
    'opens a prompt despite an invalid pattern and closes it when its caller is interrupted',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Overlay.Host, {});
        const invalidPattern = yield* Effect.forkChild(OverlayPrompt.open({ title: 'Tag', label: 'Tag', submit: 'Save', reject: 'Cancel', pattern: { source: '[unclosed', message: 'Bad regex' } }));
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
        const result = yield* Effect.forkChild(OverlayChoose.open({ title: 'Sheet', items: [{ label: 'A0', disabled: true }, { label: 'A1' }, { label: 'A2', description: 'Standard detail' }] }));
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
        const first = yield* Effect.forkChild(OverlayChoose.open({ title: 'First sheet', items: [{ label: 'A1' }] }));
        yield* Effect.yieldNow;
        const second = yield* Effect.forkChild(OverlayChoose.open({ title: 'Second sheet', items: [{ label: 'B1' }, { label: 'B2' }] }));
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
        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Overlay</title></head><body><!--app-html--></body></html>', rendered));
    }, Effect.provide(runtime)),
);
