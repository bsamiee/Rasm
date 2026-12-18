import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { Progress } from '@rasm/tui/widgets/progress';
import { Deferred, Duration, Effect, Option, Stream } from 'effect';
import { TestClock } from 'effect/testing';
import { Locator } from 'effect/ui/testing';
import { vi } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui Progress', () => {
    it.live(
        'reports working, done and clear program statuses to a native terminal session',
        Effect.fnUntraced(function* () {
            const working = yield* Deferred.make<typeof Progress.Sample.Type>();
            const finishing = yield* Deferred.make<typeof Progress.Sample.Type>();
            const samples = Stream.concat(working.pipe(Deferred.await, Stream.fromEffect), finishing.pipe(Deferred.await, Stream.fromEffect));
            const records = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { setup } = yield* TuiHarness.mount(Progress, { samples, label: 'Building', record: { id: 'build', app: 'Studio' } }, { width: 40, height: 3 });
                    const status = vi.spyOn(setup.renderer, 'setProgramStatus');
                    yield* Deferred.succeed(working, Progress.Sample.cases.Determinate.make({ value: 2, max: 8 }));
                    yield* Effect.yieldNow;
                    const running = yield* Effect.promise(() => setup.waitForFrame((frame) => frame.includes('25%')));
                    assert.include(running, '25%');
                    assert.include(running, '█');
                    assert.deepInclude(
                        status.mock.calls.map(([record]) => record),
                        { id: 'build', app: 'Studio', title: 'Building', message: '25%', state: 'working', progress: 25 },
                    );
                    yield* Deferred.succeed(finishing, Progress.Sample.cases.Determinate.make({ value: 8, max: 8 }));
                    yield* Effect.yieldNow;
                    assert.include(yield* Effect.promise(() => setup.waitForFrame((frame) => frame.includes('100%'))), '100%');
                    assert.deepInclude(
                        status.mock.calls.map(([record]) => record),
                        { id: 'build', app: 'Studio', title: 'Building', message: '100%', state: 'done' },
                    );
                    return status;
                }),
            );
            assert.deepInclude(
                records.mock.calls.map(([record]) => record),
                { id: 'build', state: 'clear' },
            );
            records.mockRestore();
        }),
    );

    it.effect.each([
        { value: 0, bar: '░░░░░░░░', text: '0%' },
        { value: 19, bar: '██▍░░░░░', text: '29.69%' },
        { value: 90, bar: '████████', text: '100%' },
    ])(
        'draws an eight-cell bar for $value/64 with eighth-cell precision',
        Effect.fnUntraced(function* ({ value, bar, text }) {
            const samples = Stream.concat(Stream.succeed(Progress.Sample.cases.Determinate.make({ value, max: 64 })), Stream.never);
            const { root } = yield* TuiHarness.play(Progress, { samples }, { width: 30, height: 3 });
            root.root.send({ _tag: 'Measured', metrics: { cells: 8, frame: Option.none(), reserve: 4 } });
            yield* root.expect(Locator.text(text, { exact: true })).toExist();
            yield* root.expect(Locator.text(bar, { exact: true })).toExist();
        }),
    );

    it.effect(
        'moves an indeterminate pulse at the frame interval without claiming a numeric percentage',
        Effect.fnUntraced(function* () {
            const samples = Stream.concat(Stream.succeed(Progress.Sample.cases.Indeterminate.make({ valueText: 'Scanning' })), Stream.never);
            const { root } = yield* TuiHarness.play(Progress, { samples }, { width: 30, height: 3 });
            root.root.send({ _tag: 'Measured', metrics: { cells: 8, frame: Option.some(Duration.millis(100)), reserve: 4 } });
            yield* root.expect(Locator.text('Scanning')).toExist();
            const before = root.root.all(Locator.tag('span')).map(Locator.textOf).join('');
            assert.strictEqual(before, '░████░░░');
            yield* TestClock.adjust(Duration.millis(100));
            yield* root.expect(Locator.text('Scanning')).toExist();
            const after = root.root.all(Locator.tag('span')).map(Locator.textOf).join('');
            assert.strictEqual(after, '░░████░░');
            assert.notMatch(root.root.text(), /\d%/v);
        }),
    );
});
