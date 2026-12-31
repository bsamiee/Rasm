import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer, vi } from '@effect/vitest';
import { Ffi } from '@rasm/darwin/ffi';
import { sdk } from '@rasm/darwin/sdk';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { Context, Effect, Layer, Schedule, Schema, Sink, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

const Entry = Schema.fromJsonString(Schema.Struct({ category: Schema.String, messageType: Schema.String, eventMessage: Schema.String, formatString: Schema.String }));

// --- [FIXTURES] ------------------------------------------------------------------------

const HANDLE = 27n;
const { darwin_unified_log_privacy_private } = sdk.enumerations.darwin_unified_log_privacy;

const listen = Effect.gen(function* () {
    const { functions } = yield* Ffi;
    const opened = vi.spyOn(functions, 'darwin_unified_log_open').mockReturnValue(HANDLE);
    const enabled = vi.spyOn(functions, 'darwin_unified_log_is_enabled').mockReturnValue(1);
    const writeSpy = vi.spyOn(functions, 'darwin_unified_log_write').mockReturnValue(1);
    const closed = vi.spyOn(functions, 'darwin_unified_log_close').mockReturnValue(undefined);
    return { log: Context.get(yield* UnifiedLog.layerNoDeps.pipe(Layer.fresh, Layer.build), SystemLog), opened, enabled, writeSpy, closed };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(nodeServices, { excludeTestServices: true })('UnifiedLog of the system log', (suite) => {
    suite.effect(
        'hands `log` each message under its category and level, marked private unless the program discloses it',
        Effect.fnUntraced(function* () {
            const subsystem = `org.example.${SecureRandom.uuidV7Unsafe()}`;
            const opened = (privacy: 'private' | 'public') =>
                UnifiedLog.layer.pipe(
                    Layer.provide(Layer.succeed(UnifiedLog.Privacy, privacy)),
                    Layer.fresh,
                    Layer.build,
                    Effect.map(Context.get(SystemLog)),
                    Effect.flatMap(({ open }) => open(subsystem)),
                );
            const [disclose, withhold] = yield* Effect.all([opened('public'), opened('private')]);
            const reader = yield* ChildProcess.make('log', ['stream', '--style', 'ndjson', '--level', 'debug', '--predicate', `subsystem == "${subsystem}"`], { stderr: 'inherit' });
            const entries = reader.stdout.pipe(
                Stream.decodeText,
                Stream.splitLines,
                Stream.filter((line) => line.startsWith('{')),
                Stream.mapEffect((line) => Schema.decodeEffect(Entry)(line)),
            );
            yield* Effect.sync(() => disclose('ready', 'Error', () => 'ready')).pipe(Effect.repeat(Schedule.spaced('100 millis').pipe(Schedule.upTo({ duration: '20 seconds' }))), Effect.forkScoped);
            const [, listed] = yield* entries.pipe(Stream.peel(Sink.head()));
            disclose('topic', 'Warn', () => 'pässword');
            withhold('other', 'Fatal', () => 'pässword');
            const [disclosed, withheld] = yield* listed.pipe(
                Stream.filter(({ category }) => category !== 'ready'),
                Stream.take(2),
                Stream.runCollect,
            );
            assert.deepStrictEqual(disclosed, { category: 'topic', messageType: 'Default', formatString: '%{public}s', eventMessage: 'pässword' });
            assert.include(withheld, { category: 'other', messageType: 'Fault', formatString: '%{private}s' });
        }),
    );
});

layer(Ffi.layer)('UnifiedLog of a scripted log', (suite) => {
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
        'opens a category again at the next message where the system gave it no log, and closes the one log it holds',
        Effect.fnUntraced(function* () {
            const { writeSpy, closed } = yield* Effect.gen(function* () {
                const mocks = yield* listen;
                mocks.opened.mockReturnValueOnce(0n);
                const write = yield* mocks.log.open('org.example.app');
                ['lost', 'kept', 'kept too'].forEach((message) => write('topic', 'Error', () => message));
                return mocks;
            }).pipe(Effect.scoped);
            assert.deepStrictEqual(
                writeSpy.mock.calls.map(([handle, , message]) => [handle, message]),
                [
                    [HANDLE, 'kept'],
                    [HANDLE, 'kept too'],
                ],
            );
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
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
