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

const LIFE = 3;

const LIMIT = 1;

// --- [TYPES] ---------------------------------------------------------------------------

interface Screen {
    readonly visible: boolean;
    readonly rows: readonly { readonly id: string; readonly left: number; readonly ending: string }[];
}

// --- [FIXTURES] ------------------------------------------------------------------------

const Page = Html.component({ name: 'Page', props: Schema.Struct({ limit: Schema.optionalKey(Schema.Int), language: Schema.optionalKey(Schema.String) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale(h.props.language ?? 'en') }, view: () => h.main.children(Toasts(h, Struct.pick(h.props, ['limit']))) }),
});

const runtime = Layer.provideMerge(TestHost.layer(), AtomRegistry.layer);

const listed = AtomRegistry.AtomRegistry.useSync((registry) => registry.get(Toasts.entries.atom).map(({ id, label, ending }) => ({ id, label, ending: ending?.by ?? 'open' })));

const endings = Effect.map(listed, (rows) => rows.map(({ label, ending }) => `${label} ${ending}`));

const posting = (id: string) => ({
    run: () => Effect.asVoid(Toasts.add({ id, label: id, duration: Duration.times(TICK, LIFE) })),
    see: ({ visible, rows }: Screen): Screen => {
        const fresh = { id, left: LIFE, ending: 'open' };
        const at = rows.findIndex((row) => row.id === id && row.ending === 'open');
        return { visible, rows: at === -1 ? [fresh, ...rows] : rows.with(at, fresh) };
    },
});

const acts = {
    post: posting('first'),
    postOther: posting('other'),
    close: { run: () => Toasts.close('first'), see: ({ visible, rows }: Screen): Screen => ({ visible, rows: rows.map((row) => (row.id === 'first' && row.ending === 'open' ? { ...row, ending: 'program' } : row)) }) },
    cover: { run: ({ visible }: Screen) => TestHost.setVisible(!visible), see: ({ visible, rows }: Screen): Screen => ({ visible: !visible, rows }) },
};

const tick = {
    run: () => TestClock.adjust(TICK),
    see: ({ visible, rows }: Screen): Screen => {
        const seen = new Set(visible ? rows.filter(({ ending }) => ending === 'open').slice(0, LIMIT) : []);
        return { visible, rows: rows.map((row) => (seen.has(row) ? { ...row, left: row.left - 1, ending: row.left === 1 ? 'time' : 'open' } : row)) };
    },
};

const press = Effect.fnUntraced(function* (name: string) {
    const play = yield* HtmlPlay.make(Page, {});
    return { play, pressed: play.click(HtmlLocator.role('button', { name })) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'gives each toast its whole time in sight, whatever is posted, closed or covered meanwhile',
    { steps: Schema.Array(Schema.Struct({ act: Schema.Literals(Struct.keys(acts)), ticks: Schema.Literals([1, 2]) })).check(Schema.isBetweenLength(5, 10)) },
    Effect.fnUntraced(
        function* ({ steps }) {
            yield* HtmlPlay.make(Page, { limit: LIMIT });
            yield* Effect.reduce(
                [acts.post, tick, ...steps.flatMap(({ act, ticks }) => [acts[act], ...Array.replicate(tick, ticks)])],
                (): Screen => ({ visible: true, rows: [] }),
                Effect.fnUntraced(function* (screen, { run, see }) {
                    yield* run(screen);
                    yield* TestHost.settle;
                    const next = see(screen);
                    assert.deepStrictEqual(
                        yield* listed,
                        next.rows.map(({ id, ending }) => ({ id, label: id, ending })),
                    );
                    return next;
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
                { label: 'Refused', details: '504 Gateway Timeout' },
            ] as const,
            Toasts.add,
        );
        const open = Effect.map(listed, (rows) => rows.flatMap(({ label, ending }) => (ending === 'open' ? [label] : [])));
        yield* TestHost.settle;
        yield* Effect.andThen(TestClock.adjust('5 seconds'), TestHost.settle);
        assert.deepStrictEqual(yield* open, ['Refused', 'Uploading', 'Lost', 'Offline', 'Exported']);
        yield* Effect.andThen(TestClock.adjust('1 day'), TestHost.settle);
        assert.deepStrictEqual(yield* open, ['Refused', 'Uploading', 'Lost', 'Offline']);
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
    { button: 'Undo', expected: { by: 'action', value: 7 } },
    { button: 'Close', expected: { by: 'close' } },
] as const)(
    'answers its asker with what ended it, for $button',
    Effect.fnUntraced(function* ({ button, expected }) {
        const { pressed } = yield* press(button);
        const asked = yield* Effect.forkChild(Toasts.ask({ label: 'Sheet removed', actions: [{ label: 'Undo', value: 7 }] }), { startImmediately: true });
        yield* TestHost.settle;
        yield* pressed;
        assert.deepStrictEqual(yield* Fiber.join(asked), expected);
    }, Effect.provide(runtime)),
);

it.effect(
    'closes a question whose asker went away, one toast without the others, then all',
    Effect.fnUntraced(function* () {
        const asked = yield* Effect.forkChild(Toasts.ask({ label: 'Remove?', actions: [{ label: 'Remove', value: true }] }), { startImmediately: true });
        const saved = yield* Toasts.add({ label: 'Saved' });
        yield* Toasts.add({ label: 'Exported' });
        yield* Fiber.interrupt(asked);
        yield* Toasts.close(saved);
        assert.deepStrictEqual(yield* endings, ['Exported open', 'Saved program', 'Remove? program']);
        yield* Toasts.close();
        assert.deepStrictEqual(yield* endings, ['Exported program', 'Saved program', 'Remove? program']);
    }, Effect.provide(AtomRegistry.layer)),
);

it.effect(
    'runs failed work again in the same toast and gives its caller the outcome of the retry',
    Effect.fnUntraced(function* () {
        const { play, pressed } = yield* press('Retry');
        const tries = yield* Ref.make(0);
        const saving = Effect.flatMap(Ref.updateAndGet(tries, Number.increment), (count) => (count === 1 ? Effect.fail('offline') : Effect.succeed('A-102')));
        const saved = yield* Effect.forkChild(saving.pipe(Toasts.track({ running: { label: 'Saving' }, success: (sheet) => ({ label: `${sheet} saved` }), failure: (reason) => ({ label: `Not saved, ${reason}` }), retry: 'Retry' })), { startImmediately: true });
        yield* TestHost.settle;
        yield* play.expect(HtmlLocator.role('alertdialog', { name: 'Error: Not saved, offline' })).toExist();
        yield* pressed;
        assert.strictEqual(yield* Fiber.join(saved), 'A-102');
        assert.deepStrictEqual(yield* endings, ['A-102 saved open']);
    }, Effect.provide(runtime)),
);

it.effect(
    'stops the work its cancel button belongs to',
    Effect.fnUntraced(function* () {
        const { pressed } = yield* press('Cancel');
        const stopped = yield* Ref.make(false);
        const saving = Effect.onInterrupt(Effect.never, () => Ref.set(stopped, true));
        const saved = yield* Effect.forkChild(saving.pipe(Toasts.track({ running: { label: 'Saving' }, success: () => undefined, failure: () => undefined, cancel: 'Cancel' })), { startImmediately: true });
        yield* TestHost.settle;
        yield* pressed;
        const exit = yield* Fiber.await(saved);
        assert.isTrue(Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause));
        assert.isTrue(yield* Ref.get(stopped));
        assert.deepStrictEqual(yield* endings, ['Saving action']);
    }, Effect.provide(runtime)),
);

it.effect(
    'shows how far running work is beside its cancel button, and stays away once a person closed it',
    Effect.fnUntraced(function* () {
        const { play, pressed } = yield* press('Close');
        const progress = Stream.concat(Stream.succeed(0.5), Stream.fromEffect(Effect.delay(Effect.succeed(0.75), '1 second')));
        yield* Effect.forkChild(Effect.never.pipe(Toasts.track({ running: { label: 'Uploading' }, progress, success: () => undefined, failure: () => undefined, cancel: 'Cancel' })), { startImmediately: true });
        yield* TestHost.settle;
        yield* play.expect(HtmlLocator.role('progressbar', { name: 'Uploading' })).toHaveAttribute('aria-valuenow', '0.5');
        yield* play.expect(HtmlLocator.role('button', { name: 'Cancel' })).toExist();
        yield* pressed;
        yield* Effect.andThen(TestClock.adjust('1 second'), TestHost.settle);
        assert.deepStrictEqual(yield* endings, ['Uploading close']);
    }, Effect.provide(runtime)),
);

it.effect.each([
    { outcome: 'success', work: Effect.succeed('A-102'), expected: ['Saving close'] },
    { outcome: 'failure', work: Effect.fail('Offline'), expected: ['Offline open', 'Saving close'] },
])(
    'comes back for a failure alone once a person closed the running work, here a $outcome',
    Effect.fnUntraced(function* ({ work, expected }) {
        const { pressed } = yield* press('Close');
        const saved = yield* Effect.forkChild(Effect.exit(Effect.delay(work, '1 second').pipe(Toasts.track({ running: { label: 'Saving' }, success: (label) => ({ label }), failure: (label) => ({ label }) }))), { startImmediately: true });
        yield* TestHost.settle;
        yield* pressed;
        yield* TestClock.adjust('1 second');
        yield* Fiber.join(saved);
        assert.deepStrictEqual(yield* endings, expected);
    }, Effect.provide(runtime)),
);
