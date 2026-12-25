import { assert, it } from '@effect/vitest';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Toasts } from '@rasm/web-ui/overlays/toasts';
import { Array, Cause, Duration, Effect, Exit, Fiber, Layer, Number, Ref, Schema, Stream, Struct } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { TestClock } from 'effect/testing';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const TICK = Duration.millis(100);

const LIFETIME_TICKS = 3;

const LIMIT = 1;

// --- [TYPES] ---------------------------------------------------------------------------

interface ExpectedState {
    readonly isVisible: boolean;
    readonly toasts: readonly { readonly id: string; readonly remainingTicks: number; readonly status: string }[];
}

// --- [FIXTURES] ------------------------------------------------------------------------

const Page = Html.component({ name: 'Page', props: Schema.Struct({ limit: Schema.optionalKey(Schema.Int), language: Schema.optionalKey(Schema.String) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale(h.props.language ?? 'en') }, view: () => h.main.children(Toasts(h, Struct.pick(h.props, ['limit']))) }),
});

const runtime = Layer.provideMerge(TestHost.layer(), AtomRegistry.layer);

const readStatuses = AtomRegistry.AtomRegistry.useSync((registry) => registry.get(Toasts.entries.atom).map(({ label, dismissal }) => `${label} ${dismissal?.reason ?? 'open'}`));

const createPost = (id: string) => ({
    run: () => Effect.asVoid(Toasts.add({ id, label: id, duration: Duration.times(TICK, LIFETIME_TICKS) })),
    predict: ({ isVisible, toasts }: ExpectedState): ExpectedState => {
        const posted = { id, remainingTicks: LIFETIME_TICKS, status: 'open' };
        const index = toasts.findIndex((toast) => toast.id === id && toast.status === 'open');
        return { isVisible, toasts: index === -1 ? [posted, ...toasts] : toasts.with(index, posted) };
    },
});

const steps = {
    post: createPost('first'),
    postOther: createPost('other'),
    close: { run: () => Toasts.close('first'), predict: ({ isVisible, toasts }: ExpectedState): ExpectedState => ({ isVisible, toasts: toasts.map((toast) => (toast.id === 'first' && toast.status === 'open' ? { ...toast, status: 'programmatic' } : toast)) }) },
    toggleVisibility: { run: ({ isVisible }: ExpectedState) => TestHost.setVisible(!isVisible), predict: ({ isVisible, toasts }: ExpectedState): ExpectedState => ({ isVisible: !isVisible, toasts }) },
};

const tick = {
    run: () => TestClock.adjust(TICK),
    predict: ({ isVisible, toasts }: ExpectedState): ExpectedState => {
        const visibleToasts = new Set(isVisible ? toasts.filter(({ status }) => status === 'open').slice(0, LIMIT) : []);
        return { isVisible, toasts: toasts.map((toast) => (visibleToasts.has(toast) ? { ...toast, remainingTicks: toast.remainingTicks - 1, status: toast.remainingTicks === 1 ? 'timeout' : 'open' } : toast)) };
    },
};

const mountWithButton = Effect.fnUntraced(function* (name: string) {
    const play = yield* HtmlPlay.make(Page, {});
    return { play, clickButton: play.click(HtmlLocator.role('button', { name })) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'gives each toast its whole time in sight, whatever is posted, closed or covered meanwhile',
    { sequence: Schema.Array(Schema.Struct({ step: Schema.Literals(Struct.keys(steps)), ticks: Schema.Literals([1, 2]) })).check(Schema.isBetweenLength(5, 10)) },
    Effect.fnUntraced(
        function* ({ sequence }) {
            yield* HtmlPlay.make(Page, { limit: LIMIT });
            yield* Effect.reduce(
                [steps.post, tick, ...sequence.flatMap(({ step, ticks }) => [steps[step], ...Array.replicate(tick, ticks)])],
                (): ExpectedState => ({ isVisible: true, toasts: [] }),
                Effect.fnUntraced(function* (state, { run, predict }) {
                    yield* run(state);
                    yield* TestHost.settle;
                    const expected = predict(state);
                    assert.deepStrictEqual(
                        yield* readStatuses,
                        expected.toasts.map(({ id, status }) => `${id} ${status}`),
                    );
                    return expected;
                }),
            );
        },
        (effect) => Effect.provide(effect, runtime),
    ),
);

it.effect(
    'leaves long text the time to read it, and keeps what a person has to see or answer',
    Effect.fnUntraced(function* () {
        yield* HtmlPlay.make(Page, { limit: 9 });
        yield* Effect.forEach(
            [
                { label: 'Saved' },
                { label: 'Exported', description: 'Twelve sheets of the courtyard set are in the project folder, each with its own title block.' },
                { label: 'Offline', tone: 'warning' },
                { label: 'Lost', tone: 'danger' },
                { label: 'Uploading', progress: 0.5 },
                { label: 'Refused', details: { content: '504 Gateway Timeout' } },
            ] as const,
            Toasts.add,
        );
        const readOpen = AtomRegistry.AtomRegistry.useSync((registry) => registry.get(Toasts.entries.atom).flatMap(({ label, dismissal }) => (dismissal === undefined ? [label] : [])));
        yield* TestHost.settle;
        yield* Effect.andThen(TestClock.adjust('5 seconds'), TestHost.settle);
        assert.deepStrictEqual(yield* readOpen, ['Refused', 'Uploading', 'Lost', 'Offline', 'Exported']);
        yield* Effect.andThen(TestClock.adjust('1 day'), TestHost.settle);
        assert.deepStrictEqual(yield* readOpen, ['Refused', 'Uploading', 'Lost', 'Offline']);
    }, Effect.provide(runtime)),
);

it.effect.each([
    { language: 'en', name: 'Error: Offline', region: 'Notifications' },
    { language: 'fa', name: 'خطا: Offline', region: 'اعلان‌ها' },
] as const)(
    'says what kind of message it is in the language of the page, $language',
    Effect.fnUntraced(function* ({ language, name, region }) {
        const play = yield* HtmlPlay.make(Page, { language });
        yield* Toasts.add({ label: 'Offline', tone: 'danger' });
        yield* TestHost.settle;
        yield* play.expect(HtmlLocator.role('alertdialog', { name })).toExist();
        yield* play.expect(HtmlLocator.role('region', { name: region })).toExist();
    }, Effect.provide(runtime)),
);

it.effect.each([
    { button: 'Undo', expected: { reason: 'action', value: 7 } },
    { button: 'Close', expected: { reason: 'close' } },
] as const)(
    'answers its asker with what ended it, for $button',
    Effect.fnUntraced(function* ({ button, expected }) {
        const { clickButton } = yield* mountWithButton(button);
        const question = yield* Effect.forkChild(Toasts.ask({ label: 'Sheet removed', actions: [{ label: 'Undo', value: 7 }] }), { startImmediately: true });
        yield* TestHost.settle;
        yield* clickButton;
        assert.deepStrictEqual(yield* Fiber.join(question), expected);
    }, Effect.provide(runtime)),
);

it.effect(
    'closes a question whose asker went away, one toast without the others, then all',
    Effect.fnUntraced(function* () {
        const question = yield* Effect.forkChild(Toasts.ask({ label: 'Remove?', actions: [{ label: 'Remove', value: true }] }), { startImmediately: true });
        const saved = yield* Toasts.add({ label: 'Saved' });
        yield* Toasts.add({ label: 'Exported' });
        yield* Fiber.interrupt(question);
        yield* Toasts.close(saved);
        assert.deepStrictEqual(yield* readStatuses, ['Exported open', 'Saved programmatic', 'Remove? programmatic']);
        yield* Toasts.close();
        assert.deepStrictEqual(yield* readStatuses, ['Exported programmatic', 'Saved programmatic', 'Remove? programmatic']);
    }, Effect.provide(AtomRegistry.layer)),
);

it.effect(
    'runs failed work again in the same toast and gives its caller the outcome of the retry',
    Effect.fnUntraced(function* () {
        const { play, clickButton } = yield* mountWithButton('Retry');
        const attempts = yield* Ref.make(0);
        const save = Effect.flatMap(Ref.updateAndGet(attempts, Number.increment), (count) => (count === 1 ? Effect.fail('offline') : Effect.succeed('A-102')));
        const saved = yield* Effect.forkChild(save.pipe(Toasts.track({ running: { label: 'Saving' }, success: (sheet) => ({ label: `${sheet} saved` }), failure: (reason) => ({ label: `Not saved, ${reason}` }), retryLabel: 'Retry' })), { startImmediately: true });
        yield* TestHost.settle;
        yield* play.expect(HtmlLocator.role('alertdialog', { name: 'Error: Not saved, offline' })).toExist();
        yield* clickButton;
        assert.strictEqual(yield* Fiber.join(saved), 'A-102');
        assert.deepStrictEqual(yield* readStatuses, ['A-102 saved open']);
    }, Effect.provide(runtime)),
);

it.effect(
    'stops the work its cancel button belongs to',
    Effect.fnUntraced(function* () {
        const { clickButton } = yield* mountWithButton('Cancel');
        const isInterrupted = yield* Ref.make(false);
        const save = Effect.onInterrupt(Effect.never, () => Ref.set(isInterrupted, true));
        const saved = yield* Effect.forkChild(save.pipe(Toasts.track({ running: { label: 'Saving' }, success: () => undefined, failure: () => undefined, cancelLabel: 'Cancel' })), { startImmediately: true });
        yield* TestHost.settle;
        yield* clickButton;
        const exit = yield* Fiber.await(saved);
        assert.isTrue(Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause));
        assert.isTrue(yield* Ref.get(isInterrupted));
        assert.deepStrictEqual(yield* readStatuses, ['Saving action']);
    }, Effect.provide(runtime)),
);

it.effect(
    'shows how far running work is beside its cancel button, and stays away once a person closed it',
    Effect.fnUntraced(function* () {
        const { play, clickButton } = yield* mountWithButton('Close');
        const progress = Stream.concat(Stream.succeed(0.5), Stream.fromEffect(Effect.delay(Effect.succeed(0.75), '1 second')));
        yield* Effect.forkChild(Effect.never.pipe(Toasts.track({ running: { label: 'Uploading' }, progress, success: () => undefined, failure: () => undefined, cancelLabel: 'Cancel' })), { startImmediately: true });
        yield* TestHost.settle;
        yield* Toasts.add({ label: 'Exporting', progress: 0.2, dismissible: false });
        yield* TestHost.settle;
        yield* play.expect(HtmlLocator.role('progressbar', { name: 'Exporting' })).toHaveAttribute('aria-valuenow', '0.2');
        yield* play.expect(HtmlLocator.role('progressbar', { name: 'Uploading' })).toHaveAttribute('aria-valuenow', '0.5');
        yield* play.expect(HtmlLocator.role('button', { name: 'Cancel' })).toExist();
        yield* clickButton;
        yield* Effect.andThen(TestClock.adjust('1 second'), TestHost.settle);
        assert.deepStrictEqual(yield* readStatuses, ['Exporting open', 'Uploading close']);
    }, Effect.provide(runtime)),
);

it.effect.each([
    { outcome: 'success', work: Effect.succeed('A-102'), expected: ['Saving close'] },
    { outcome: 'failure', work: Effect.fail('Offline'), expected: ['Offline open', 'Saving close'] },
])(
    'comes back for a failure alone once a person closed the running work, here a $outcome',
    Effect.fnUntraced(function* ({ work, expected }) {
        const { clickButton } = yield* mountWithButton('Close');
        const saved = yield* Effect.forkChild(Effect.exit(Effect.delay(work, '1 second').pipe(Toasts.track({ running: { label: 'Saving' }, success: (label) => ({ label }), failure: (label) => ({ label }) }))), { startImmediately: true });
        yield* TestHost.settle;
        yield* clickButton;
        yield* TestClock.adjust('1 second');
        yield* Fiber.join(saved);
        assert.deepStrictEqual(yield* readStatuses, expected);
    }, Effect.provide(runtime)),
);
