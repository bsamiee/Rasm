import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiOverlay } from '@rasm/tui/overlay';
import { mountTui } from '@rasm/tui/testing/mount-tui';
import { playTui } from '@rasm/tui/testing/play-tui';
import { Toaster } from '@rasm/tui/widgets/toaster';
import { Duration, Effect, Layer, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 40, height: 12, theme: { depth: 24 } } as const;

const App = OpenTui.component({ name: 'App', props: Schema.Struct({ claims: Schema.optional(Schema.Boolean) }), model: Schema.Int, message: Schema.Literal('claimed') }).make({
    init: () => 0,
    update: ($) => $.model + 1,
    subscriptions: ({ props }) => [props.claims === true && TuiKeymap.subscribe([{ on: 'dismiss', message: 'claimed' }])],
    view: (h, claimed) => h.text(`claimed:${claimed}`),
});

const corner = Layer.build(Toaster.layer({ limit: 2, placement: TuiOverlay.Placement.cases.Aligned.make({ horizontal: 'end', vertical: 'end' }) }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('Toaster', () => {
    it.live(
        'draws toasts pushed before and after it starts in its corner, and clears them on a click and on Escape',
        Effect.fnUntraced(function* () {
            const { provide, setup, frame, click, press } = yield* mountTui(App, {}, STAGE);
            yield* provide(Toaster.push({ id: 'loaded', tone: 'accent', text: 'Loaded' }));
            yield* provide(corner);
            yield* provide(Toaster.push({ id: 'saved', tone: 'success', text: 'Saved' }));
            const rows = (yield* Effect.promise(() => setup.waitForFrame((drawn) => drawn.includes('Loaded') && drawn.includes('Saved')))).split('\n');
            const top = rows.findIndex((row) => row.includes('Loaded'));
            assert.isAbove(top, 0);
            assert.isAbove(
                rows.findIndex((row) => row.includes('Saved')),
                top,
            );
            yield* click(rows[top]?.indexOf('Loaded') ?? 0, top);
            assert.notInclude(yield* frame, 'Loaded');
            yield* press('escape');
            assert.notInclude(yield* frame, 'Saved');
        }),
    );

    it.effect(
        'shows the newest toasts up to its limit, updates one in place, and reveals the next on a click',
        Effect.fnUntraced(function* () {
            const { overlay, provide } = yield* playTui(OpenTuiPlay.make(App, {}), STAGE);
            yield* provide(corner);
            yield* provide(Toaster.push({ id: 'one', tone: 'accent', text: 'Index opened' }));
            yield* provide(Toaster.push({ id: 'two', tone: 'warning', text: 'Partial import' }));
            yield* provide(Toaster.push({ id: 'three', tone: 'success', text: 'Export complete' }));
            yield* overlay.expect(Locator.text('Index opened')).toBeAbsent();
            yield* overlay.expect(Locator.text('Partial import')).toExist();
            yield* overlay.expect(Locator.text('Export complete')).toExist();
            yield* provide(Toaster.push({ id: 'two', tone: 'warning', text: 'Import retried' }));
            yield* overlay.expect(Locator.text('Partial import')).toBeAbsent();
            yield* overlay.expect(Locator.text('Import retried')).toHaveCount(1);
            yield* overlay.click('Export complete');
            yield* overlay.expect(Locator.text('Export complete')).toBeAbsent();
            yield* overlay.expect(Locator.text('Index opened')).toExist();
        }),
    );

    it.effect(
        'dismisses the newest toast on Escape',
        Effect.fnUntraced(function* () {
            const { overlay, provide, press } = yield* playTui(OpenTuiPlay.make(App, {}), STAGE);
            yield* provide(corner);
            yield* provide(Toaster.push({ id: 'first', tone: 'accent', text: 'First notice' }));
            yield* provide(Toaster.push({ id: 'second', tone: 'warning', text: 'Second notice' }));
            yield* overlay.expect(Locator.text('Second notice')).toExist();
            yield* press('escape');
            yield* overlay.expect(Locator.text('Second notice')).toBeAbsent();
            yield* overlay.expect(Locator.text('First notice')).toExist();
        }),
    );

    it.effect(
        'leaves Escape to content that claims it',
        Effect.fnUntraced(function* () {
            const { root, overlay, provide, press } = yield* playTui(OpenTuiPlay.make(App, { claims: true }), STAGE);
            yield* provide(corner);
            yield* provide(Toaster.push({ id: 'kept', tone: 'accent', text: 'Kept notice' }));
            yield* press('escape');
            yield* root.expect(Locator.text('claimed:1')).toExist();
            yield* overlay.expect(Locator.text('Kept notice')).toExist();
        }),
    );

    it.effect(
        'removes a toast once its duration passes since its last update, and keeps one without a duration',
        Effect.fnUntraced(function* () {
            const { overlay, provide } = yield* playTui(OpenTuiPlay.make(App, {}), STAGE);
            yield* provide(corner);
            yield* provide(Toaster.push({ id: 'persistent', tone: 'warning', text: 'Needs attention' }));
            yield* provide(Toaster.push({ id: 'timed', tone: 'success', text: 'Saving', duration: Duration.seconds(2) }));
            yield* overlay.expect(Locator.text('Saving')).toExist();
            yield* TestClock.adjust(Duration.millis(1500));
            yield* provide(Toaster.push({ id: 'timed', tone: 'success', text: 'Completed', duration: Duration.seconds(2) }));
            yield* overlay.expect(Locator.text('Completed')).toExist();
            yield* TestClock.adjust(Duration.millis(1999));
            yield* overlay.expect(Locator.text('Completed')).toExist();
            yield* TestClock.adjust(Duration.millis(1));
            yield* overlay.expect(Locator.text('Completed')).toBeAbsent();
            yield* overlay.expect(Locator.text('Needs attention')).toExist();
        }),
    );
});
