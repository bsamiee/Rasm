import { watch } from 'node:fs';
import { layer } from '@effect/platform-node/NodeServices';
import { describe, expect, it } from '@effect/vitest';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { ByteSize, ConfigProvider, DateTime, Deferred, Duration, Effect, FileSystem, Formatter, Layer, Option, Schema } from 'effect';
import { TestClock, TestConsole } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

type Rotation = NonNullable<NonNullable<Parameters<typeof NodeTelemetry.layer>[0]['file']>['rotation']>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SETTINGS = { resource: { serviceName: 'rotation-fixture' }, sdk: { metricReaders: [], spanProcessors: [], logRecordProcessors: [] } };
const BODY = 'x'.repeat(300);

// --- [MODELS] --------------------------------------------------------------------------

const Line = Schema.fromJsonString(Schema.Struct({ body: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const fixture = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const directory = yield* fs.makeTempDirectoryScoped();
    const file = `${directory}/events.log`;
    return {
        fs,
        directory,
        file,
        read: (path = file) =>
            fs.readFileString(path).pipe(
                Effect.flatMap((text) => Effect.forEach(text.trimEnd().split('\n'), (line) => Schema.decodeEffect(Line)(line))),
                Effect.map((lines) => lines.map(({ body }) => body)),
            ),
        seed: (body: string, path = file) => fs.writeFileString(path, `${Formatter.formatJson({ body })}\n`),
    };
});

const fileLogger = (path: string, rotation: Rotation = {}) => NodeTelemetry.layer({ ...SETTINGS, file: { path, rotation } });

const configuredLogger = (target: Pick<Parameters<typeof NodeTelemetry.layerFromConfig>[0], 'target' | 'file'>, log: Readonly<Record<string, string>>) => NodeTelemetry.layerFromConfig({ ...SETTINGS, ...target }).pipe(Layer.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ log }))));

const write = (file: string, rotation: Rotation, body: string) => Effect.logInfo(body).pipe(Effect.provide(fileLogger(file, rotation)));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('configured log file rotation', () => {
    it.effect.each([
        { size: '256', backup: true, expected: [BODY] },
        { size: ' 2 MiB ', backup: false, expected: ['before', BODY] },
    ])('applies configured size $size to the log file', ({ size, backup, expected }) =>
        Effect.gen(function* () {
            const { fs, file, read, seed } = yield* fixture;
            yield* seed('before');
            yield* Effect.logInfo(BODY).pipe(Effect.provide(configuredLogger({ target: 'file', file }, { size })));

            expect(yield* fs.exists(`${file}.1`)).toBe(backup);
            expect(yield* read()).toStrictEqual(expected);
        }).pipe(Effect.provide(layer)),
    );

    it.effect.each([
        { age: '60', elapsed: '61 seconds' },
        { age: 'PT2H', elapsed: '121 minutes' },
        { age: ' 500 millis ', elapsed: '501 millis' },
    ] as const)('uses age $age to rotate the pre-existing log after $elapsed', ({ age, elapsed }) =>
        Effect.gen(function* () {
            const { fs, file, seed, read } = yield* fixture;
            yield* seed('before');
            const info = yield* fs.stat(file);
            const created = info.birthtime.pipe(
                Option.filter((date) => date.getTime() > 0),
                Option.orElse(() => info.mtime),
                Option.getOrThrow,
            );
            yield* TestClock.setTime(created.getTime());
            yield* TestClock.adjust(elapsed);
            yield* Effect.logInfo('after').pipe(Effect.provide(configuredLogger({ target: 'file', file }, { age })));

            expect(yield* read(`${file}.1`)).toStrictEqual(['before']);
            expect(yield* read()).toStrictEqual(['after']);
        }).pipe(Effect.provide(layer)),
    );

    it.effect.each([
        { setting: 'size', value: '0' },
        { setting: 'size', value: '-1' },
        { setting: 'age', value: '0' },
        { setting: 'age', value: 'Infinity' },
        { setting: 'backups', value: '0' },
        { setting: 'backups', value: '1.5' },
    ])('reports invalid configured rotation $setting=$value instead of failing startup', ({ setting, value }) =>
        Effect.gen(function* () {
            yield* Effect.void.pipe(Effect.provide(configuredLogger({ target: 'stderr' }, { [setting]: value })));
            const recorded = yield* TestConsole.errorLines;

            expect(recorded).toStrictEqual([expect.stringContaining('setting value unrecognized, default kept')]);
            expect(recorded.at(0)).toContain(`log.${setting}`);
        }),
    );

    it.effect('uses a configured positive backup count to prune the oldest file', () =>
        Effect.gen(function* () {
            const { fs, file, read, seed } = yield* fixture;
            yield* Effect.all([seed('current'), seed('recent', `${file}.1`), seed('earlier', `${file}.2`), seed('oldest', `${file}.3`)]);
            yield* Effect.logInfo('new').pipe(Effect.provide(configuredLogger({ target: 'file', file }, { size: '1', backups: ' 3 ' })));

            expect(yield* fs.exists(`${file}.4`)).toBe(false);
            expect(yield* Effect.all([read(), read(`${file}.1`), read(`${file}.2`), read(`${file}.3`)])).toStrictEqual([['new'], ['current'], ['recent'], ['earlier']]);
        }).pipe(Effect.provide(layer)),
    );

    it.effect('rotates only once the next batch exceeds the byte limit and retains the newest backups', () =>
        Effect.gen(function* () {
            const { directory, fs, file, read, seed } = yield* fixture;
            const rotation = { size: ByteSize.bytes(4096), backups: 2 };
            yield* seed('first');
            yield* write(file, rotation, 'second');

            expect(yield* fs.readDirectory(directory)).toStrictEqual(['events.log']);
            expect(yield* read()).toStrictEqual(['first', 'second']);

            const overflow = ['a', 'b', 'c'].map((value) => value.repeat(4096));
            yield* Effect.forEach(overflow, (body) => write(file, rotation, body), { discard: true });

            expect((yield* fs.readDirectory(directory)).toSorted()).toStrictEqual(['events.log', 'events.log.1', 'events.log.2']);
            expect(yield* Effect.all([read(), read(`${file}.1`), read(`${file}.2`)])).toStrictEqual([['c'.repeat(4096)], ['b'.repeat(4096)], ['a'.repeat(4096)]]);
        }).pipe(Effect.provide(layer)),
    );

    it.effect('rotates a pre-existing file once its configured age elapses, not before', () =>
        Effect.gen(function* () {
            const { fs, file, read, seed } = yield* fixture;
            yield* seed('old');
            const info = yield* fs.stat(file);
            const created = info.birthtime.pipe(
                Option.filter((date) => date.getTime() > 0),
                Option.orElse(() => info.mtime),
                Option.getOrThrow,
            );
            yield* TestClock.setTime(created.getTime());
            const rotation = { age: Duration.seconds(2) };
            yield* write(file, rotation, 'before');

            expect(yield* read()).toStrictEqual(['old', 'before']);

            yield* TestClock.adjust('2 seconds');
            yield* write(file, rotation, 'after');

            expect(yield* read(`${file}.1`)).toStrictEqual(['old', 'before']);
            expect(yield* read()).toStrictEqual(['after']);
        }).pipe(Effect.provide(layer)),
    );

    it.effect('counts UTF-8 bytes instead of characters when deciding rotation', () =>
        Effect.gen(function* () {
            const { file, read, seed } = yield* fixture;
            yield* seed('old');
            const body = 'é'.repeat(2048);
            yield* write(file, { size: ByteSize.bytes(3000) }, body);

            expect(yield* read(`${file}.1`)).toStrictEqual(['old']);
            expect(yield* read()).toStrictEqual([body]);
        }).pipe(Effect.provide(layer)),
    );

    it.effect('drains the remaining batch at scope closure and prunes an expired backup', () =>
        Effect.gen(function* () {
            const { fs, file, read, seed } = yield* fixture;
            yield* seed('expired', `${file}.1`);
            const old = DateTime.toDate(DateTime.makeUnsafe('2025-01-01T00:00:00.000Z'));
            yield* fs.utimes(`${file}.1`, old, old);
            yield* TestClock.setTime(old.getTime() + 60_000);
            yield* Effect.gen(function* () {
                yield* Effect.logInfo('tail');

                expect(yield* fs.exists(file)).toBe(false);
            }).pipe(Effect.provide(fileLogger(file, { age: Duration.seconds(30), batchWindow: '1 minute' })));

            expect(yield* read()).toStrictEqual(['tail']);
            expect(yield* fs.exists(`${file}.1`)).toBe(false);
        }).pipe(Effect.provide(layer)),
    );

    it.live('reopens the active pathname after an external inode replacement while the logger is running', () =>
        Effect.gen(function* () {
            const { fs, file, read, seed } = yield* fixture;
            yield* seed('original');
            const changed = yield* Deferred.make<undefined>();
            const run = Effect.runSyncWith(yield* Effect.context<never>());
            yield* Effect.acquireRelease(
                Effect.sync(() =>
                    watch(file, () => {
                        changed.pipe(Deferred.succeed(undefined), run);
                    }),
                ),
                (watcher) => Effect.sync(() => watcher.close()),
            );
            yield* Effect.gen(function* () {
                yield* Effect.logInfo('first');
                yield* Deferred.await(changed).pipe(Effect.timeout('5 seconds'));

                expect(yield* read()).toStrictEqual(['original', 'first']);

                yield* fs.rename(file, `${file}.external`);
                yield* seed('external');
                yield* Effect.logInfo('second');
            }).pipe(Effect.provide(fileLogger(file)));

            expect(yield* read()).toStrictEqual(['external', 'second']);
            expect(yield* read(`${file}.external`)).toStrictEqual(['original', 'first']);
        }).pipe(Effect.provide(layer)),
    );

    it.effect.each([
        { elapsed: 29_999, expectedLock: Option.some('foreign'), backup: Option.none(), expected: ['old', 'fresh'] },
        { elapsed: 30_000, expectedLock: Option.none(), backup: Option.some(['old']), expected: ['fresh'] },
    ])('only reclaims an expired foreign rotation lock at $elapsed milliseconds', ({ elapsed, expectedLock, backup, expected }) =>
        Effect.gen(function* () {
            const { fs, file, read, seed } = yield* fixture;
            const lock = `${file}.lock`;
            yield* seed('old');
            yield* fs.writeFileString(lock, 'foreign');
            const timestamp = DateTime.toDate(DateTime.makeUnsafe('2025-01-02T03:04:05.000Z'));
            yield* fs.utimes(lock, timestamp, timestamp);
            yield* TestClock.setTime(timestamp.getTime() + elapsed);
            yield* write(file, { size: ByteSize.bytes(8) }, 'fresh');

            expect(yield* Effect.option(fs.readFileString(lock))).toStrictEqual(expectedLock);
            expect(yield* Effect.option(read(`${file}.1`))).toStrictEqual(backup);
            expect(yield* read()).toStrictEqual(expected);
        }).pipe(Effect.provide(layer)),
    );
});
