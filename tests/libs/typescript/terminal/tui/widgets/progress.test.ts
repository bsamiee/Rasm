import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { createTestRenderer } from '@opentui/core/testing';
import { TuiHost } from '@rasm/tui/host';
import { TuiTheme } from '@rasm/tui/theme';
import { TuiProgress } from '@rasm/tui/widgets/progress';
import { Deferred, Duration, Effect, Layer, Option, Result, Stream } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { TestClock } from 'effect/testing';
import { Renderer } from 'effect/ui';
import { Locator } from 'effect/ui/testing';
import { vi } from 'vitest';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 30, height: 3, theme: {} };

const tenths = (value: number) => ({ _tag: 'Determinate', value, max: 10 }) as const;

const sampled = (sample: { readonly value: number; readonly max: number; readonly valueText?: string }) => Stream.concat(Stream.succeed({ _tag: 'Determinate', ...sample } as const), Stream.never);

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiProgress', () => {
    it.live.each([
        { label: 'successful completion', finish: (done: Deferred.Deferred<void, Error>) => Deferred.succeed(done, undefined), frameMatch: '100%', finalRecord: { id: 'build', app: 'Studio', title: 'Building', message: '100%', state: 'done' } },
        { label: 'stream failure', finish: (done: Deferred.Deferred<void, Error>) => Deferred.fail(done, new Error('disk full')), frameMatch: 'disk full', finalRecord: { id: 'build', app: 'Studio', title: 'Building', message: 'disk full', state: 'error' } },
    ] as const)(
        'reports $label to the terminal, then clears its record once unmounted',
        Effect.fnUntraced(function* ({ finish, frameMatch, finalRecord }) {
            const working = yield* Deferred.make<{ readonly _tag: 'Determinate'; readonly value: number; readonly max: number }>();
            const done = yield* Deferred.make<void, Error>();
            const samples = Stream.concat(working.pipe(Deferred.await, Stream.fromEffect), done.pipe(Deferred.await, Stream.fromEffect, Stream.drain));
            const session = yield* Effect.acquireRelease(
                Effect.promise(() => createTestRenderer({ width: 40, height: 3 })),
                (opened) => Effect.promise(() => opened.dispose()),
            );
            using status = vi.spyOn(session.renderer, 'setProgramStatus');
            const context = yield* Layer.build(TuiHost.layerRenderer(session.renderer, { theme: Result.getOrThrow(TuiTheme.of()) }));
            yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* Renderer.mount(TuiProgress, { samples, label: 'Building', programStatus: { id: 'build', app: 'Studio' } }, session.renderer.root).pipe(Effect.provideContext(context));
                    yield* Effect.promise(() => session.flush());
                    yield* Deferred.succeed(working, { _tag: 'Determinate' as const, value: 2, max: 8 });
                    yield* Effect.promise(() => session.waitForFrame((frame) => frame.includes('25%')));
                    yield* finish(done);
                    yield* Effect.promise(() => session.waitForFrame((frame) => frame.includes(frameMatch)));
                }),
            );
            assert.deepStrictEqual(
                status.mock.calls.map(([record]) => record),
                [{ id: 'build', app: 'Studio', title: 'Building', state: 'working' }, { id: 'build', app: 'Studio', title: 'Building', message: '25%', state: 'working', progress: 25 }, finalRecord, { id: 'build', state: 'clear' }],
            );
        }),
    );

    it.effect.each([
        { name: 'nothing done', samples: sampled({ value: 0, max: 64 }), cells: 8, bar: '░░░░░░░░', text: '0%' },
        { name: 'a fraction to an eighth of a cell', samples: sampled({ value: 19, max: 64 }), cells: 8, bar: '██▍░░░░░', text: '30%' },
        { name: 'a value over its maximum as complete', samples: sampled({ value: 90, max: 64 }), cells: 8, bar: '████████', text: '100%' },
        { name: 'its own text beside the fill', samples: sampled({ value: 2, max: 8, valueText: '2 of 8' }), cells: 8, bar: '██░░░░░░', text: '2 of 8' },
        { name: 'a stream that ended without a sample as complete', samples: Stream.empty, cells: 8, bar: '████████', text: '100%' },
        { name: 'a failure where the work stopped', samples: sampled({ value: 4, max: 8 }).pipe(Stream.take(1), Stream.concat(Stream.fail(new Error('network reset')))), cells: 8, bar: '████░░░░', text: 'network reset' },
        { name: 'a failure before any sample as empty', samples: Stream.fail(new Error('network reset')), cells: 8, bar: '░░░░░░░░', text: 'network reset' },
        { name: 'no cell in a terminal without room', samples: sampled({ value: 1, max: 2 }), cells: 0, bar: '', text: '50%' },
    ])(
        'draws $name',
        Effect.fnUntraced(function* ({ samples, cells, bar, text }) {
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(TuiProgress, { samples }), STAGE);
            root.root.send({ _tag: 'Measured', metrics: { cells, frame: Option.none(), widthMethod: 'unicode' } });
            yield* root.expect(Locator.text(text)).toExist();
            assert.strictEqual(root.root.all(Locator.tag('span')).map(Locator.textOf).join(''), bar);
        }),
    );

    it.effect(
        'moves an indeterminate pulse a cell per frame and back from the end, claiming no percentage',
        Effect.fnUntraced(
            function* () {
                const samples = Stream.concat(Stream.succeed({ _tag: 'Indeterminate' as const, valueText: 'Scanning' }), Stream.never);
                const { root } = yield* TestApp.headless(OpenTuiPlay.make(TuiProgress, { samples }), STAGE);
                root.root.send({ _tag: 'Measured', metrics: { cells: 8, frame: Option.some(Duration.millis(100)), widthMethod: 'unicode' } });
                yield* root.expect(Locator.text('Scanning')).toExist();
                const frames = yield* Effect.forEach([0, 99, 1, 100, 100, 100], (millis) => TestClock.adjust(Duration.millis(millis)).pipe(Effect.map(() => root.root.text())));
                assert.deepStrictEqual(
                    frames,
                    ['░████░░░', '░████░░░', '░░████░░', '░░░████░', '░░░░████', '░░░████░'].map((bar) => `${bar}Scanning`),
                );
            },
            Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor: true, canAnimate: true, canPrompt: true }),
        ),
    );

    it.effect(
        'holds an indeterminate pulse still where the terminal shows no animation',
        Effect.fnUntraced(
            function* () {
                const samples = Stream.concat(Stream.succeed({ _tag: 'Indeterminate' as const }), Stream.never);
                const { root } = yield* TestApp.headless(OpenTuiPlay.make(TuiProgress, { samples }), STAGE);
                root.root.send({ _tag: 'Measured', metrics: { cells: 8, frame: Option.some(Duration.millis(100)), widthMethod: 'unicode' } });
                const first = root.root.text();
                yield* TestClock.adjust(Duration.seconds(3));
                assert.strictEqual(root.root.text(), first);
            },
            Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor: true, canAnimate: false, canPrompt: true }),
        ),
    );

    it.effect(
        'starts over with the samples of the next job, and hears no more of the last one',
        Effect.fnUntraced(function* () {
            const late = yield* Deferred.make<ReturnType<typeof tenths>>();
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(TuiProgress, { samples: Stream.concat(Stream.succeed(tenths(7)), Stream.fromEffect(Deferred.await(late))) }), STAGE);
            yield* root.expect(Locator.text('70%')).toExist();
            root.root.setProps({ samples: Stream.concat(Stream.succeed(tenths(2)), Stream.never) });
            yield* root.expect(Locator.text('20%')).toExist();
            yield* Deferred.succeed(late, tenths(9));
            yield* TestClock.adjust(Duration.seconds(1));
            yield* root.expect(Locator.text('20%')).toExist();
        }),
    );
});
