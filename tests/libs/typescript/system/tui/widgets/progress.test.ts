import { assert, describe, it } from '@effect/vitest';
import { createTestRenderer } from '@opentui/core/testing';
import { TuiHarness } from '@rasm/tui/harness';
import { TuiHost } from '@rasm/tui/host';
import { Theme } from '@rasm/tui/theme';
import { Progress } from '@rasm/tui/widgets/progress';
import { Deferred, Duration, Effect, Layer, Option, Stream } from 'effect';
import { TestClock } from 'effect/testing';
import { Renderer } from 'effect/ui';
import { Locator } from 'effect/ui/testing';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 30, height: 3 };

// --- [OPERATIONS] ----------------------------------------------------------------------

const sampled = (sample: Parameters<typeof Progress.Sample.cases.Determinate.make>[0]) => Stream.concat(Stream.succeed(Progress.Sample.cases.Determinate.make(sample)), Stream.never);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Progress', () => {
    it.live.each([
        { label: 'successful completion', settle: (done: Deferred.Deferred<void, Error>) => Deferred.succeed(done, undefined), frameMatch: '100%', finalRecord: { id: 'build', app: 'Studio', title: 'Building', message: '100%', state: 'done' } },
        { label: 'stream failure', settle: (done: Deferred.Deferred<void, Error>) => Deferred.fail(done, new Error('disk full')), frameMatch: 'disk full', finalRecord: { id: 'build', app: 'Studio', title: 'Building', message: 'disk full', state: 'error' } },
    ] as const)(
        'reports $label to the terminal, then clears its record once unmounted',
        Effect.fnUntraced(function* ({ settle, frameMatch, finalRecord }) {
            const working = yield* Deferred.make<(typeof Progress.Sample)['Type']>();
            const done = yield* Deferred.make<void, Error>();
            const samples = Stream.concat(working.pipe(Deferred.await, Stream.fromEffect), done.pipe(Deferred.await, Stream.fromEffect, Stream.drain));
            const session = yield* Effect.acquireRelease(
                Effect.promise(() => createTestRenderer({ width: 40, height: 3 })),
                (opened) => Effect.promise(() => opened.dispose()),
            );
            using status = vi.spyOn(session.renderer, 'setProgramStatus');
            const context = yield* Layer.build(TuiHost.layer(session.renderer, Effect.fromResult(Theme.of({ terminal: Option.none() }))));
            yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* Renderer.mount(Progress, { samples, label: 'Building', record: { id: 'build', app: 'Studio' } }, session.renderer.root).pipe(Effect.provideContext(context));
                    yield* Effect.promise(() => session.flush());
                    yield* Deferred.succeed(working, Progress.Sample.cases.Determinate.make({ value: 2, max: 8 }));
                    yield* Effect.promise(() => session.waitForFrame((frame) => frame.includes('25%')));
                    yield* settle(done);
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
        { name: 'a fraction to an eighth of a cell', samples: sampled({ value: 19, max: 64 }), cells: 8, bar: '██▍░░░░░', text: '29.69%' },
        { name: 'a value over its maximum as complete', samples: sampled({ value: 90, max: 64 }), cells: 8, bar: '████████', text: '100%' },
        { name: 'its own text beside the fill', samples: sampled({ value: 2, max: 8, valueText: '2 of 8' }), cells: 8, bar: '██░░░░░░', text: '2 of 8' },
        { name: 'a stream that ended without a sample as complete', samples: Stream.empty, cells: 8, bar: '████████', text: '100%' },
        { name: 'a failure where the work stopped', samples: sampled({ value: 4, max: 8 }).pipe(Stream.take(1), Stream.concat(Stream.fail(new Error('network reset')))), cells: 8, bar: '████░░░░', text: 'network reset' },
        { name: 'a failure before any sample as empty', samples: Stream.fail(new Error('network reset')), cells: 8, bar: '░░░░░░░░', text: 'network reset' },
        { name: 'no cell in a terminal without room', samples: sampled({ value: 1, max: 2 }), cells: 0, bar: '', text: '50%' },
    ])(
        'draws $name',
        Effect.fnUntraced(function* ({ samples, cells, bar, text }) {
            const { root } = yield* TuiHarness.play(Progress, { samples }, STAGE);
            root.root.send({ _tag: 'Measured', metrics: { cells, frame: Option.none(), reserve: 4 } });
            yield* root.expect(Locator.text(text, { exact: true })).toExist();
            assert.strictEqual(root.root.all(Locator.tag('span')).map(Locator.textOf).join(''), bar);
        }),
    );

    it.effect(
        'moves an indeterminate pulse a cell per frame and back from the end, claiming no percentage',
        Effect.fnUntraced(function* () {
            const samples = Stream.concat(Stream.succeed(Progress.Sample.cases.Indeterminate.make({ valueText: 'Scanning' })), Stream.never);
            const { root } = yield* TuiHarness.play(Progress, { samples }, STAGE);
            root.root.send({ _tag: 'Measured', metrics: { cells: 8, frame: Option.some(Duration.millis(100)), reserve: 4 } });
            yield* root.expect(Locator.text('Scanning')).toExist();
            const frames = yield* Effect.forEach([0, 99, 1, 100, 100, 100], (millis) => TestClock.adjust(Duration.millis(millis)).pipe(Effect.map(() => root.root.text())));
            assert.deepStrictEqual(
                frames,
                ['░████░░░', '░████░░░', '░░████░░', '░░░████░', '░░░░████', '░░░████░'].map((bar) => `${bar}Scanning`),
            );
        }),
    );
});
