import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiToasts } from '@rasm/tui/overlays/toasts';
import { Deferred, Duration, Effect, Fiber, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { Locator } from 'effect/ui/testing';
import { headlessApp } from '#/headless-app';
import { renderedApp } from '#/rendered-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 40, height: 14, theme: { depth: 24 }, toasts: { limit: 2 } } as const;

const App = OpenTui.component({ name: 'App', props: Schema.Struct({ claims: Schema.optional(Schema.Boolean) }), model: Schema.Int, message: Schema.Literal('claimed') }).make({
    init: () => 0,
    update: ($) => $.model + 1,
    subscriptions: ({ props }) => [props.claims === true && TuiKeymap.subscribe([{ on: 'dismiss', message: 'claimed' }])],
    view: (h, claimed) => h.text(`claimed:${claimed}`),
});

const add = (toast: Parameters<TuiToasts['Service']['add']>[0]) => TuiToasts.use(({ add: show }) => show(toast));

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiToasts', () => {
    it.live(
        'draws toasts in the lower right corner, a description under its title, and closes one on a click and the newest on Escape',
        Effect.fnUntraced(function* () {
            const { provide, setup, frame, act, press } = yield* renderedApp(App, {}, STAGE);
            yield* provide(add({ title: 'Loaded', description: '12 files' }));
            yield* provide(add({ title: 'Saved', tone: 'success' }));
            const rows = (yield* Effect.promise(() => setup.waitForFrame((drawn) => drawn.includes('Loaded') && drawn.includes('Saved')))).split('\n');
            const top = rows.findIndex((row) => row.includes('Loaded'));
            const left = rows[top]?.indexOf('Loaded') ?? 0;
            assert.isAbove(left, STAGE.width / 2);
            assert.strictEqual(rows[top + 1]?.indexOf('12 files'), left);
            assert.isAbove(
                rows.findIndex((row) => row.includes('Saved')),
                top + 1,
            );
            yield* act(() => setup.mockMouse.click(left, top));
            assert.notInclude(yield* frame, 'Loaded');
            yield* press('escape');
            assert.notInclude(yield* frame, 'Saved');
        }),
    );

    it.effect(
        'shows the newest toasts up to its limit, replaces one in place, and reveals the next on a click',
        Effect.fnUntraced(function* () {
            const { overlay, provide } = yield* headlessApp(OpenTuiPlay.make(App, {}), STAGE);
            yield* provide(add({ title: 'Index opened' }));
            const id = yield* provide(add({ title: 'Partial import', tone: 'warning' }));
            yield* provide(add({ title: 'Export complete' }));
            yield* overlay.expect(Locator.text('Index opened')).toBeAbsent();
            yield* overlay.expect(Locator.text('Partial import')).toExist();
            yield* overlay.expect(Locator.text('Export complete')).toExist();
            yield* provide(add({ id, title: 'Import retried' }));
            yield* overlay.expect(Locator.text('Partial import')).toBeAbsent();
            yield* overlay.expect(Locator.text('Import retried')).toHaveCount(1);
            yield* overlay.click('Export complete');
            yield* overlay.expect(Locator.text('Export complete')).toBeAbsent();
            yield* overlay.expect(Locator.text('Index opened')).toExist();
        }),
    );

    it.effect(
        'leaves Escape to content that claims it',
        Effect.fnUntraced(function* () {
            const { root, overlay, provide, press } = yield* headlessApp(OpenTuiPlay.make(App, { claims: true }), STAGE);
            yield* provide(add({ title: 'Kept notice' }));
            yield* press('escape');
            yield* root.expect(Locator.text('claimed:1')).toExist();
            yield* overlay.expect(Locator.text('Kept notice')).toExist();
        }),
    );

    it.effect(
        'removes a toast once its duration passes since its last change, and keeps one without a duration',
        Effect.fnUntraced(function* () {
            const { overlay, provide } = yield* headlessApp(OpenTuiPlay.make(App, {}), STAGE);
            yield* provide(add({ title: 'Needs attention' }));
            yield* provide(add({ id: 'timed', title: 'Saving', duration: '2 seconds' }));
            yield* overlay.expect(Locator.text('Saving')).toExist();
            yield* TestClock.adjust(Duration.millis(1500));
            yield* provide(add({ id: 'timed', title: 'Completed', duration: '2 seconds' }));
            yield* overlay.expect(Locator.text('Completed')).toExist();
            yield* TestClock.adjust(Duration.millis(1999));
            yield* overlay.expect(Locator.text('Completed')).toExist();
            yield* TestClock.adjust(Duration.millis(1));
            yield* overlay.expect(Locator.text('Completed')).toBeAbsent();
            yield* overlay.expect(Locator.text('Needs attention')).toExist();
        }),
    );

    it.effect.each([
        { name: 'its value', finish: (done: Deferred.Deferred<number, string>) => Deferred.succeed(done, 3), shown: 'Exported 3' },
        { name: 'its error', finish: (done: Deferred.Deferred<number, string>) => Deferred.fail(done, 'disk full'), shown: 'Failed: disk full' },
    ])(
        'follows an effect from its start to $name in one toast',
        Effect.fnUntraced(function* ({ finish, shown }) {
            const { overlay, provide } = yield* headlessApp(OpenTuiPlay.make(App, {}), STAGE);
            const done = yield* Deferred.make<number, string>();
            const tracked = Deferred.await(done).pipe(TuiToasts.track({ loading: { title: 'Exporting' }, success: (count) => ({ title: `Exported ${count}` }), failure: (error) => ({ title: `Failed: ${error}`, tone: 'danger' }) }));
            const running = yield* provide(Effect.forkChild(tracked, { startImmediately: true }));
            yield* overlay.expect(Locator.text('Exporting')).toExist();
            yield* finish(done);
            yield* Fiber.await(running);
            yield* overlay.expect(Locator.text('Exporting')).toBeAbsent();
            yield* overlay.expect(Locator.text(shown)).toExist();
        }),
    );

    it.effect(
        'closes the toast of an effect that is interrupted',
        Effect.fnUntraced(function* () {
            const { overlay, provide } = yield* headlessApp(OpenTuiPlay.make(App, {}), STAGE);
            const running = yield* provide(Effect.never.pipe(TuiToasts.track({ loading: { title: 'Exporting' }, success: () => ({ title: 'Exported' }), failure: () => ({ title: 'Failed' }) }), Effect.forkChild({ startImmediately: true })));
            yield* overlay.expect(Locator.text('Exporting')).toExist();
            yield* Fiber.interrupt(running);
            yield* overlay.expect(Locator.text('Exporting')).toBeAbsent();
        }),
    );
});
