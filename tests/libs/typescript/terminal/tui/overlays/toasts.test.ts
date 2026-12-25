import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiToasts } from '@rasm/tui/overlays/toasts';
import { Cause, Deferred, Duration, Effect, Fiber, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { Locator } from 'effect/ui/testing';
import { TestApp } from '#/test-app';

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
            const { provide, setup, frame, act, press } = yield* TestApp.rendered(App, {}, STAGE);
            yield* provide(add({ title: 'Loaded', description: '12 files' }));
            yield* provide(add({ title: 'Saved', tone: 'success' }));
            const rows = (yield* Effect.promise(() => setup.waitForFrame((currentFrame) => currentFrame.includes('Loaded') && currentFrame.includes('Saved')))).split('\n');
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
            const { overlay, provide } = yield* TestApp.headless(OpenTuiPlay.make(App, {}), STAGE);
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
            const { root, overlay, provide, press } = yield* TestApp.headless(OpenTuiPlay.make(App, { claims: true }), STAGE);
            yield* provide(add({ title: 'Kept notice' }));
            yield* press('escape');
            yield* root.expect(Locator.text('claimed:1')).toExist();
            yield* overlay.expect(Locator.text('Kept notice')).toExist();
        }),
    );

    it.effect(
        'removes each toast once its duration passes since its last change, drawn or waiting behind newer ones, and keeps one without',
        Effect.fnUntraced(function* () {
            const { overlay, provide } = yield* TestApp.headless(OpenTuiPlay.make(App, {}), STAGE);
            const visibleTitles = () => ['Lasting', 'Saving', 'Saved', 'First', 'Second', 'Third'].filter((title) => overlay.root.all(Locator.text(title)).length > 0);
            yield* provide(add({ title: 'Lasting' }));
            yield* provide(Effect.forEach(['First', 'Second', 'Third'], (title) => add({ title, duration: '2 seconds' }), { discard: true }));
            yield* provide(add({ id: 'timed', title: 'Saving', duration: '2 seconds' }));
            yield* overlay.expect(Locator.text('Saving')).toExist();
            assert.deepStrictEqual(visibleTitles(), ['Saving', 'Third']);
            yield* TestClock.adjust(Duration.millis(1500));
            yield* provide(add({ id: 'timed', title: 'Saved', duration: '2 seconds' }));
            yield* TestClock.adjust(Duration.millis(500));
            yield* overlay.expect(Locator.text('Lasting')).toExist();
            assert.deepStrictEqual(visibleTitles(), ['Lasting', 'Saved']);
            yield* TestClock.adjust(Duration.millis(1499));
            assert.deepStrictEqual(visibleTitles(), ['Lasting', 'Saved']);
            yield* TestClock.adjust(Duration.millis(1));
            yield* overlay.expect(Locator.text('Saved')).toBeAbsent();
            yield* provide(add({ id: 'timed', title: 'Saving', duration: '2 seconds' }));
            yield* provide(add({ id: 'timed', title: 'Saved' }));
            yield* TestClock.adjust(Duration.minutes(1));
            yield* overlay.expect(Locator.text('Saved')).toExist();
        }),
    );

    it.effect.each([
        { name: 'its value', finish: (done: Deferred.Deferred<number, Error>) => Deferred.succeed(done, 3), expectedTitle: 'Exported 3' },
        { name: 'its error', finish: (done: Deferred.Deferred<number, Error>) => Deferred.fail(done, new Error('disk full')), expectedTitle: 'Failed: disk full' },
        { name: 'its crash', finish: (done: Deferred.Deferred<number, Error>) => Deferred.die(done, new Error('out of memory')), expectedTitle: 'Failed: out of memory' },
    ])(
        'follows an effect from its start to $name in one toast',
        Effect.fnUntraced(function* ({ finish, expectedTitle }) {
            const { overlay, provide } = yield* TestApp.headless(OpenTuiPlay.make(App, {}), STAGE);
            const done = yield* Deferred.make<number, Error>();
            const tracked = Deferred.await(done).pipe(
                TuiToasts.track({
                    loading: { title: 'Exporting' },
                    success: (count) => ({ title: `Exported ${count}` }),
                    failure: (cause) => ({
                        title: `Failed: ${Cause.prettyErrors(cause)
                            .map(({ message }) => message)
                            .join(', ')}`,
                        tone: 'danger',
                    }),
                }),
            );
            const running = yield* provide(Effect.forkChild(tracked, { startImmediately: true }));
            yield* overlay.expect(Locator.text('Exporting')).toExist();
            yield* finish(done);
            yield* Fiber.await(running);
            yield* overlay.expect(Locator.text('Exporting')).toBeAbsent();
            yield* overlay.expect(Locator.text(expectedTitle)).toExist();
        }),
    );

    it.effect(
        'closes the toast of an effect that is interrupted',
        Effect.fnUntraced(function* () {
            const { overlay, provide } = yield* TestApp.headless(OpenTuiPlay.make(App, {}), STAGE);
            const running = yield* provide(Effect.never.pipe(TuiToasts.track({ loading: { title: 'Exporting' }, success: () => ({ title: 'Exported' }), failure: () => ({ title: 'Failed' }) }), Effect.forkChild({ startImmediately: true })));
            yield* overlay.expect(Locator.text('Exporting')).toExist();
            yield* Fiber.interrupt(running);
            yield* overlay.expect(Locator.text('Exporting')).toBeAbsent();
        }),
    );
});
