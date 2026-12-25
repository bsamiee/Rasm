import { globSync, watch } from 'node:fs';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { LogFile } from '@rasm/telemetry/logs/file';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Array, ByteSize, ConfigProvider, DateTime, Deferred, Duration, Effect, FileSystem, Formatter, Layer, Schema, Stream, Struct } from 'effect';
import { Ndjson } from 'effect/encoding';
import { ChildProcess } from 'effect/process';
import { TestClock, TestConsole } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Ndjson.decodeSchema(LogFile.Line);
const decodeLine = Schema.decodeUnknownEffect(Schema.fromJsonString(LogFile.Line));

// --- [FIXTURES] ------------------------------------------------------------------------

const temporaryLog = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const directory = yield* fs.makeTempDirectoryScoped();
    const file = `${directory}/events.log`;
    return {
        fs,
        directory,
        file,
        bodies: (path = file) => fs.stream(path).pipe(Stream.pipeThroughChannel(decode()), Stream.map(Struct.get('body')), Stream.runCollect),
        seed: (body: string, path = file) => fs.writeFileString(path, `${Formatter.formatJson({ timestamp: '2025-01-01T00:00:00.000000Z', severity_text: 'INFO', severity_number: 9, body, resource: {} })}\n`),
    };
});

const logger = (path: string | undefined, log: Readonly<Record<string, string>> = {}, rotation: NonNullable<Parameters<typeof NodeTelemetry.layer>[0]['file']> = {}) =>
    NodeTelemetry.layerConfig(NodeTelemetry.environment({ resource: { serviceName: 'ingest' }, metrics: Layer.empty, exporters: Layer.empty, ...(path !== undefined && { file: { path, ...rotation } }) })).pipe(Layer.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ log }))));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { size: '256', rotated: ['before'], current: ['x'.repeat(300)] },
    { size: ' 2 MiB ', rotated: undefined, current: ['before', 'x'.repeat(300)] },
])(
    'rotates by the configured size $size',
    Effect.fnUntraced(function* ({ size, rotated, current }) {
        const { fs, file, bodies, seed } = yield* temporaryLog;
        yield* seed('before');
        yield* Effect.logInfo('x'.repeat(300)).pipe(Effect.provide(logger(file, { size })));
        const backup = `${file}.1`;
        assert.deepStrictEqual(yield* Effect.flatMap(fs.exists(backup), (exists) => (exists ? bodies(backup) : Effect.undefined)), rotated);
        assert.deepStrictEqual(yield* bodies(), current);
    }, Effect.provide(layer)),
);

it.effect.each([
    { age: '60', milliseconds: 60_000 },
    { age: 'PT2H', milliseconds: 7_200_000 },
    { age: ' 500 millis ', milliseconds: 500 },
])(
    'rotates a file once it reaches the configured age $age',
    Effect.fnUntraced(function* ({ age, milliseconds }) {
        const { fs, file, bodies, seed } = yield* temporaryLog;
        yield* seed('old');
        const created = yield* fs.stat(file).pipe(Effect.map(Struct.get('birthtime')), Effect.flatMap(Effect.fromOption));
        yield* TestClock.setTime(created.getTime() + milliseconds - 1);
        yield* Effect.logInfo('before').pipe(Effect.provide(logger(file, { age })));
        assert.deepStrictEqual(yield* bodies(), ['old', 'before']);
        yield* TestClock.adjust('1 millis');
        yield* Effect.logInfo('after').pipe(Effect.provide(logger(file, { age })));
        assert.deepStrictEqual(yield* Effect.all([bodies(`${file}.1`), bodies()]), [['old', 'before'], ['after']]);
    }, Effect.provide(layer)),
);

it.effect.each([
    { setting: 'size', value: '0' },
    { setting: 'age', value: '0' },
    { setting: 'age', value: 'Infinity' },
    { setting: 'backups', value: '0' },
    { setting: 'backups', value: '1.5' },
])(
    'reports a refused $setting of $value and starts with the default',
    Effect.fnUntraced(function* ({ setting, value }) {
        yield* Effect.logInfo('started').pipe(Effect.provide(logger(undefined, { [setting]: value })));
        const lines = yield* TestConsole.errorLines;
        const records = yield* Effect.forEach(lines, (line) => decodeLine(line));
        assert.deepStrictEqual(
            records.map(({ severity_text, attributes }) => [severity_text, attributes?.['setting'], attributes?.['value']]),
            [
                ['WARN', `log.${setting}`, value],
                ['INFO', undefined, undefined],
            ],
        );
    }),
);

it.effect(
    'keeps the newest backups up to the configured count',
    Effect.fnUntraced(function* () {
        const { fs, directory, file, bodies } = yield* temporaryLog;
        yield* Effect.forEach(['first', 'second', 'third', 'fourth'], (body) => Effect.logInfo(body).pipe(Effect.provide(logger(file, { size: '1', backups: ' 2 ' }))));
        assert.sameMembers(yield* fs.readDirectory(directory), ['events.log', 'events.log.1', 'events.log.2', 'events.log.lock']);
        assert.deepStrictEqual(yield* Effect.all([bodies(), bodies(`${file}.1`), bodies(`${file}.2`)]), [['fourth'], ['third'], ['second']]);
    }, Effect.provide(layer)),
);

it.effect(
    'measures the size in UTF-8 bytes',
    Effect.fnUntraced(function* () {
        const { file, bodies, seed } = yield* temporaryLog;
        const body = 'é'.repeat(2048);
        yield* seed('old');
        yield* Effect.logInfo(body).pipe(Effect.provide(logger(file, {}, { size: ByteSize.bytes(3000) })));
        assert.deepStrictEqual(yield* Effect.all([bodies(`${file}.1`), bodies()]), [['old'], [body]]);
    }, Effect.provide(layer)),
);

it.effect(
    'divides a batch over the size between records',
    Effect.fnUntraced(function* () {
        const { file, bodies } = yield* temporaryLog;
        const records = ['a', 'b', 'c', 'd'].map((letter) => letter.repeat(1000));
        yield* Effect.forEach(records, (body) => Effect.logInfo(body)).pipe(Effect.provide(logger(file, {}, { size: ByteSize.bytes(3000) })));
        assert.deepStrictEqual(yield* Effect.all([bodies(`${file}.1`), bodies()]), [records.slice(0, 2), records.slice(2)]);
    }, Effect.provide(layer)),
);

it.effect(
    'writes the records still waiting for their batch when its scope closes',
    Effect.fnUntraced(function* () {
        const { fs, file, bodies } = yield* temporaryLog;
        const pending = yield* Effect.logInfo('last').pipe(Effect.andThen(fs.exists(file)), Effect.provide(logger(file, {}, { batchWindow: '1 minute' })));
        assert.isFalse(pending);
        assert.deepStrictEqual(yield* bodies(), ['last']);
    }, Effect.provide(layer)),
);

it.effect(
    'removes backups past the age',
    Effect.fnUntraced(function* () {
        const { fs, file, seed } = yield* temporaryLog;
        yield* Effect.all([seed('expired', `${file}.2`), seed('recent', `${file}.1`)]);
        const now = DateTime.makeUnsafe('2025-01-01T00:01:00.000Z');
        const modifiedAt = (age: Duration.Input) => now.pipe(DateTime.subtractDuration(age), DateTime.toDate);
        yield* Effect.all([fs.utimes(`${file}.2`, modifiedAt('30 seconds'), modifiedAt('30 seconds')), fs.utimes(`${file}.1`, modifiedAt('29 seconds'), modifiedAt('29 seconds'))]);
        yield* now.pipe(DateTime.toEpochMillis, TestClock.setTime);
        yield* Effect.logInfo('new').pipe(Effect.provide(logger(file, {}, { age: Duration.seconds(30) })));
        assert.deepStrictEqual(yield* Effect.all([fs.exists(`${file}.2`), fs.exists(`${file}.1`)]), [false, true]);
    }, Effect.provide(layer)),
);

it.effect(
    'follows the path when another process replaces the file',
    Effect.fnUntraced(function* () {
        const { fs, file, bodies, seed } = yield* temporaryLog;
        yield* seed('original');
        const firstWrite = yield* Deferred.make<void>();
        yield* Effect.acquireRelease(
            Effect.sync(() =>
                watch(file, () => {
                    Deferred.doneUnsafe(firstWrite, Effect.void);
                }),
            ),
            (watcher) => Effect.sync(() => watcher.close()),
        );
        yield* Effect.gen(function* () {
            yield* Effect.logInfo('first');
            yield* TestClock.adjust('1 second');
            yield* Deferred.await(firstWrite);
            yield* fs.rename(file, `${file}.moved`);
            yield* seed('replacement');
            yield* Effect.logInfo('second');
        }).pipe(Effect.provide(logger(file, {}, { batchWindow: '1 second' })));
        assert.deepStrictEqual(yield* Effect.all([bodies(`${file}.moved`), bodies()]), [
            ['original', 'first'],
            ['replacement', 'second'],
        ]);
    }, Effect.provide(layer)),
);

it.effect(
    'appends without rotating while another process rotates, and rotates once that process is killed',
    Effect.fnUntraced(function* () {
        const { file, bodies, seed } = yield* temporaryLog;
        yield* seed('old');
        const holder = `import { DatabaseSync } from 'node:sqlite'; const lock = new DatabaseSync(process.argv[1]); lock.exec('BEGIN EXCLUSIVE'); process.stdout.write('held'); setInterval(() => lock.isOpen, 1000);`;
        const other = yield* ChildProcess.make(process.execPath, ['--input-type=module', '--eval', holder, `${file}.lock`]);
        yield* Stream.runHead(other.stdout);
        const write = (body: string) => Effect.logInfo(body).pipe(Effect.provide(logger(file, {}, { size: ByteSize.bytes(8) })));
        yield* write('during');
        assert.deepStrictEqual(yield* bodies(), ['old', 'during']);
        yield* other.kill({ killSignal: 'SIGKILL' });
        yield* write('after');
        assert.deepStrictEqual(yield* Effect.all([bodies(`${file}.1`), bodies()]), [['old', 'during'], ['after']]);
    }, Effect.provide(layer)),
);

it.live(
    'keeps every record of processes that rotate one file side by side',
    Effect.fnUntraced(function* () {
        const { directory, file, bodies } = yield* temporaryLog;
        const writer = `
            import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
            import { ByteSize, Effect, Layer } from 'effect';
            const [, path, name] = process.argv;
            const file = { path, size: ByteSize.bytes(4096), backups: 400, batchWindow: 1 };
            Effect.forEach(Array(500).keys(), (index) => Effect.logInfo(name + index).pipe(Effect.andThen(index % 10 === 0 ? Effect.sleep(1) : Effect.void)), { discard: true }).pipe(
                Effect.provide(NodeTelemetry.layer({ resource: { serviceName: name }, file, metrics: Layer.empty, exporters: Layer.empty })),
                Effect.runPromise,
            );
        `;
        const names = ['a', 'b', 'c', 'd'];
        const codes = yield* Effect.forEach(names, (name) => ChildProcess.make(process.execPath, ['--input-type=module', '--eval', writer, file, name], { cwd: import.meta.dirname }).pipe(Effect.flatMap(({ exitCode }) => exitCode)), { concurrency: 'unbounded' });
        assert.deepStrictEqual(codes, [0, 0, 0, 0]);
        const files = globSync(LogFile.glob, { cwd: directory });
        const fileBodies = yield* Effect.forEach(files, (name) => bodies(`${directory}/${name}`));
        assert.isAbove(files.length, names.length);
        assert.deepStrictEqual(fileBodies.flat().toSorted(), names.flatMap((name) => Array.makeBy(500, (index) => `${name}${index}`)).toSorted());
    }, Effect.provide(layer)),
);

it.effect(
    'reports a file it cannot write once and lets the program continue',
    Effect.fnUntraced(function* () {
        const { fs, directory } = yield* temporaryLog;
        yield* fs.writeFileString(`${directory}/file`, '');
        const completed = yield* Effect.gen(function* () {
            yield* Effect.logInfo('first');
            yield* TestClock.adjust('1 second');
            yield* Effect.logInfo('second');
            return 'completed';
        }).pipe(Effect.provide(logger(`${directory}/file/events.log`, {}, { batchWindow: '1 second' })));
        assert.strictEqual(completed, 'completed');
        assert.lengthOf(yield* TestConsole.errorLines, 1);
    }, Effect.provide(layer)),
);
