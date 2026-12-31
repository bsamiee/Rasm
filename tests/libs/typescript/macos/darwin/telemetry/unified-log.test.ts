import { assert, layer, vi } from '@effect/vitest';
import { Ffi } from '@rasm/darwin/ffi';
import { sdk } from '@rasm/darwin/sdk';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { Context, Effect, Exit, Layer, Scope } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const { darwin_unified_log_privacy_private, darwin_unified_log_privacy_public } = sdk.enumerations.darwin_unified_log_privacy;

// --- [FIXTURES] ------------------------------------------------------------------------

const HANDLE = 27n;

const listen = Effect.gen(function* () {
    const { functions } = yield* Ffi;
    const opened = vi.spyOn(functions, 'darwin_unified_log_open').mockReturnValue(HANDLE);
    const enabled = vi.spyOn(functions, 'darwin_unified_log_is_enabled').mockReturnValue(1);
    const writeSpy = vi.spyOn(functions, 'darwin_unified_log_write').mockReturnValue(1);
    const closed = vi.spyOn(functions, 'darwin_unified_log_close').mockReturnValue(undefined);
    return { log: Context.get(yield* UnifiedLog.layerNoDeps.pipe(Layer.fresh, Layer.build), SystemLog), opened, enabled, writeSpy, closed };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Ffi.layer)('UnifiedLog', (suite) => {
    suite.effect(
        'keeps privacy local to each writer, even when both write to the same subsystem',
        Effect.fnUntraced(function* () {
            const { log, opened, writeSpy } = yield* listen;
            const publicLog = yield* UnifiedLog.layerNoDeps.pipe(Layer.provide(Layer.succeed(UnifiedLog.Privacy, 'public')), Layer.build, Effect.map(Context.get(SystemLog)));
            const publish = yield* publicLog.open('org.example.app');
            const withhold = yield* log.open('org.example.app');
            opened.mockReturnValueOnce(31n).mockReturnValueOnce(52n);
            publish('topic', 'Warn', () => 'pässword');
            withhold('other', 'Fatal', () => 'pässword');
            assert.deepStrictEqual(opened.mock.calls, [
                ['org.example.app', 'topic'],
                ['org.example.app', 'other'],
            ]);
            assert.deepStrictEqual(writeSpy.mock.calls, [
                [31n, 0, 'pässword', darwin_unified_log_privacy_public],
                [52n, 0x11, 'pässword', darwin_unified_log_privacy_private],
            ]);
        }),
    );

    suite.effect.each([
        { level: 'Trace', type: 0x02 },
        { level: 'Debug', type: 0x02 },
        { level: 'Info', type: 0x01 },
        { level: 'Warn', type: 0x00 },
        { level: 'Error', type: 0x10 },
        { level: 'Fatal', type: 0x11 },
    ] as const)(
        'writes $level as the <os/log.h> type $type, private to the reader',
        Effect.fnUntraced(function* ({ level, type }) {
            const { log, writeSpy } = yield* listen;
            const write = yield* log.open('org.example.app');
            write('topic', level, () => 'started');
            assert.deepStrictEqual(writeSpy.mock.calls, [[HANDLE, type, 'started', darwin_unified_log_privacy_private]]);
        }),
    );

    suite.effect(
        'writes no message at the thresholds `All` and `None`, between two it writes',
        Effect.fnUntraced(function* () {
            const { log, writeSpy } = yield* listen;
            const write = yield* log.open('org.example.app');
            (['Warn', 'All', 'None', 'Fatal'] as const).forEach((level) => write('topic', level, () => level));
            assert.deepStrictEqual(
                writeSpy.mock.calls.map((call) => call[2]),
                ['Warn', 'Fatal'],
            );
        }),
    );

    suite.effect(
        'leaves a message of a disabled type unevaluated',
        Effect.fnUntraced(function* () {
            const { log, enabled } = yield* listen;
            enabled.mockReturnValue(0);
            const message = vi.fn<() => string>(() => 'started');
            const write = yield* log.open('org.example.app');
            write('topic', 'Info', message);
            assert.deepStrictEqual(enabled.mock.calls, [[HANDLE, 0x01]]);
            assert.strictEqual(message.mock.calls.length, 0);
        }),
    );

    suite.effect(
        'refuses a subsystem holding a NUL',
        Effect.fnUntraced(function* () {
            const { log } = yield* listen;
            assert.strictEqual((yield* Effect.flip(log.open('org\0example'))).reason._tag, 'BadArgument');
        }),
    );

    suite.effect(
        'keeps one handle for each category, and replaces a NUL that would end a category or message early',
        Effect.fnUntraced(function* () {
            const { log, opened, writeSpy } = yield* listen;
            opened.mockReturnValueOnce(31n).mockReturnValueOnce(52n);
            const write = yield* log.open('org.example.app');
            ['topic', 'topic\0name', 'topic'].forEach((category) => write(category, 'Error', () => category));
            assert.deepStrictEqual(opened.mock.calls, [
                ['org.example.app', 'topic'],
                ['org.example.app', 'topic\uFFFDname'],
            ]);
            assert.deepStrictEqual(
                writeSpy.mock.calls.map(([handle, , message]) => [handle, message]),
                [
                    [31n, 'topic'],
                    [52n, 'topic\uFFFDname'],
                    [31n, 'topic'],
                ],
            );
        }),
    );

    suite.effect(
        'retries a failed open, formats only enabled messages and never replays a refused write',
        Effect.fnUntraced(function* () {
            const message = vi.fn<() => string>().mockReturnValue('ready');
            const { opened, enabled, writeSpy, closed } = yield* Effect.gen(function* () {
                const mocks = yield* listen;
                mocks.opened.mockReturnValueOnce(0n);
                mocks.enabled.mockReturnValueOnce(0);
                mocks.writeSpy.mockReturnValueOnce(0);
                const write = yield* mocks.log.open('org.example.app');
                (['Warn', 'Debug', 'Info'] as const).forEach((level) => write('topic', level, message));
                return mocks;
            }).pipe(Effect.scoped);
            assert.deepStrictEqual(opened.mock.calls, [
                ['org.example.app', 'topic'],
                ['org.example.app', 'topic'],
            ]);
            assert.deepStrictEqual(enabled.mock.calls, [
                [HANDLE, 2],
                [HANDLE, 1],
            ]);
            assert.strictEqual(message.mock.calls.length, 1);
            assert.deepStrictEqual(writeSpy.mock.calls, [[HANDLE, 1, 'ready', darwin_unified_log_privacy_private]]);
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
        }),
    );

    suite.effect(
        'skips a write if formatting the message closed its handle',
        Effect.fnUntraced(function* () {
            const scope = yield* Scope.fork(yield* Effect.scope);
            const { log, closed, writeSpy } = yield* Scope.provide(listen, scope);
            const write = yield* log.open('org.example.app');
            const run = Effect.runSyncWith(yield* Effect.context());
            write('topic', 'Info', () => {
                run(Scope.close(scope, Exit.void));
                return 'closed';
            });
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
            assert.deepStrictEqual(writeSpy.mock.calls, []);
        }),
    );

    suite.effect(
        'closes its handles with its scope and stops accepting writes through old handles',
        Effect.fnUntraced(function* () {
            const { log, write, writeSpy, closed } = yield* Effect.gen(function* () {
                const mocks = yield* listen;
                const put = yield* mocks.log.open('org.example.app');
                put('topic', 'Error', () => 'recorded');
                assert.deepStrictEqual(mocks.closed.mock.calls, []);
                return { ...mocks, write: put };
            }).pipe(Effect.scoped);
            write('topic', 'Error', () => 'after close');
            assert.deepStrictEqual(writeSpy.mock.calls, [[HANDLE, 0x10, 'recorded', darwin_unified_log_privacy_private]]);
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
            assert.strictEqual((yield* Effect.flip(log.open('org.example.app'))).reason._tag, 'BadResource');
        }),
    );
});
