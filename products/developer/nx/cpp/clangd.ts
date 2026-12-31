import { Buffer } from 'node:buffer';
import { existsSync } from 'node:fs';
import { basename, delimiter, dirname, extname, join, posix, resolve, sep } from 'node:path';
import process from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { CompilerCache } from '@rasm/compilation/compiler-cache';
import { Includes } from '@rasm/compilation/includes';
import { NxError } from '@rasm/nx/errors';
import { ExecutorCommand } from '@rasm/nx/executor-command';
import { NxWorkspace } from '@rasm/nx/workspace';
import { inheritProcess } from '@rasm/process/inherit';
import { runProcess } from '@rasm/process/run';
import { Array, type Cause, Duration, Effect, FileSystem, MutableRef, Option, Pool, Pull, Queue, Schema, ScopedCache, Stream, String, Struct, UndefinedOr } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const CONTENT_LENGTH = /^content-length:\s*(?<length>\d+)/imv;
const HEADER_END = Buffer.from('\r\n\r\n');
const LEVELS = ['error', 'warning', 'notice', 'hint'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Dependencies = Schema.Struct({ 'file-deps': Schema.Array(Schema.String) });
const Position = Schema.Struct({ start: Schema.Struct({ line: Schema.Int, character: Schema.Int }) });
const Scan = Schema.fromJsonString(Schema.Struct({ modules: Schema.Array(Dependencies), 'translation-units': Schema.NonEmptyArray(Schema.Struct({ commands: Schema.NonEmptyArray(Dependencies) })) }));

const Published = Schema.fromJsonString(
    Schema.Struct({
        method: Schema.Literal('textDocument/publishDiagnostics'),
        params: Schema.Struct({
            uri: Schema.String,
            version: Schema.Int,
            diagnostics: Schema.Array(
                Schema.Struct({
                    range: Position,
                    severity: Schema.optionalKey(Schema.Int),
                    code: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
                    message: Schema.String,
                    relatedInformation: Schema.optionalKey(Schema.Array(Schema.Struct({ location: Schema.Struct({ uri: Schema.String, range: Position }), message: Schema.String }))),
                }),
            ),
        }),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePublished = Schema.decodeUnknownOption(Published);
const decodeScan = Schema.decodeEffect(Scan);
const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

const ambiguous = (command: string) => (process.platform === 'win32' ? /['\\]|""/v.test(command) : /[\t\n\r]|\\$|[A-Za-z]:\\/v.test(command) || (command.includes('"') && /\\[^"$\\`]/v.test(command)));

const framed = (method: string, params: object, id?: number) => {
    const body = encodeJson({ jsonrpc: '2.0', method, params, ...(id !== undefined && { id }) });
    return `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`;
};

const frames = (held: Buffer, piece: Uint8Array) => {
    const chunk = Buffer.concat([held, piece]);
    const messages = Array.unfold(0, (offset) => {
        const end = chunk.indexOf(HEADER_END, offset);
        const start = end + HEADER_END.length;
        const length = CONTENT_LENGTH.exec(chunk.toString('ascii', offset, end))?.groups?.['length'];
        const next = start + Number(length ?? 0);
        return end === -1 || next > chunk.length ? Option.none() : Option.some([{ next, message: decodePublished(chunk.toString('utf-8', start, next)) }, next] as const);
    });
    return [chunk.subarray(messages.at(-1)?.next ?? 0), Array.getSomes(messages.map(Struct.get('message')))] as const;
};

const Clangd = Effect.fnUntraced(function* (root: string, parallel: number, database?: string) {
    const fs = yield* FileSystem.FileSystem;
    const { getOrCompute } = yield* CompilerCache(root);
    const { stdout } = yield* runProcess(['clangd', '--version'], { cwd: root });
    const { stdout: listed } = yield* runProcess(['git', 'ls-files', '-coz', '--exclude-standard', '--', ...Includes.extensions.map((extension) => `*.${extension}`)], { cwd: root });
    const { roots, located } = new Includes({ root });
    const workspace = new RegExp(`(?:${roots.map(RegExp.escape).join('|')})(?=[${RegExp.escape(sep + delimiter)}="']|$)`, 'gv');
    const normalized = (word: string) => word.split(workspace);
    const driver = [import.meta.url, import.meta.resolve('@rasm/compilation/includes')].map((url) => hashFile(fileURLToPath(url)));
    const identity = [driver, stdout, [...Includes.environment, 'CLANGD_FLAGS', 'CMAKE_SYSTEM_ENVIRONMENT_ID', 'SDKROOT', 'DEVELOPER_DIR', 'TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET'].map((name) => UndefinedOr.map(process.env[name], normalized))];
    const entries = yield* UndefinedOr.match(database, {
        onUndefined: () => Effect.succeed([]),
        onDefined: (path) => {
            const file = resolve(root, path);
            const folder = dirname(file);
            return Effect.map(NxWorkspace.decodeFile(Includes.Database, file), (rows) => rows.map((row) => ({ ...row, directory: resolve(folder, row.directory) })));
        },
    });
    const commands = Map.groupBy(entries, ({ directory, file }) => located(resolve(directory, file)));
    const parser = yield* Effect.cached(ExecutorCommand.parse);
    const invocationOf = Effect.fnUntraced(function* (row: (typeof entries)[number]) {
        const { command, directory } = row;
        const parsed = () => (command === undefined || ambiguous(command) ? Effect.succeedNone : Effect.map(parser, (parse) => parse(command)));
        const flags = row.arguments === undefined ? yield* parsed() : Option.some(row.arguments);
        return Option.map(flags, (words) => ({ directory, flags: words }));
    });
    const shaders = commands.keys().filter((file) => extname(file) === '.metal');
    const compiler = yield* Effect.cached(Effect.map(runProcess(['clang', '-print-prog-name=clang'], { cwd: root }), (result) => result.stdout.trim()));
    const standalone = Effect.fnUntraced(function* (file: string, config?: string) {
        const text = yield* UndefinedOr.match(config, { onUndefined: () => Effect.succeed(''), onDefined: (path) => fs.readFileString(join(root, path)) });
        const flags = Array.fromIterable(String.linesIterator(text)).map(String.trim).filter(String.isNonEmpty);
        const fallback = config === undefined && (extname(file) === '' || extname(file) === '.h') ? ['-xobjective-c++-header'] : [];
        return { directory: dirname(join(root, config ?? file)), flags: [yield* compiler, ...flags, ...fallback, '-c', join(root, file)] as const };
    });
    const scan = Effect.fnUntraced(function* (directory: string, flags: readonly string[]) {
        const result = yield* runProcess(['nice', 'clang-scan-deps', '-j', '1', '-format=experimental-full', '--', ...flags], { cwd: directory });
        const report = yield* decodeScan(result.stdout);
        const inputs = [...report.modules, ...report['translation-units'].flatMap(Struct.get('commands'))].flatMap(Struct.get('file-deps'));
        return Array.dedupe([...inputs, ...Includes.inputs(flags)].filter((path) => !NxWorkspace.isStorePath(path)).map((path) => located(resolve(directory, path))));
    }, Effect.option);

    const openWorker = Effect.fnUntraced(function* (directory: string | undefined) {
        const inbox = yield* Queue.unbounded<string, Cause.Done>();
        const versions = MutableRef.make(0);
        const opening = [framed('initialize', { processId: null, rootUri: pathToFileURL(root).href, capabilities: { textDocument: { publishDiagnostics: { relatedInformation: true, versionSupport: true } } } }, 1), framed('initialized', {})].join('');
        yield* Queue.offer(inbox, opening);
        const databases = Array.fromNullishOr(directory).map((path) => `--compile-commands-dir=${path}`);
        const handle = yield* ChildProcess.make('nice', ['clangd', ...databases, '--query-driver=/usr/bin/clang', '-j=1', '--background-index=false', '--pch-storage=memory', '--log=error'], {
            cwd: root,
            stdin: Stream.encodeText(Stream.fromQueue(inbox)),
            stderr: 'ignore',
            extendEnv: true,
            forceKillAfter: '100 millis',
        }).pipe(Effect.provide(inheritProcess()));
        yield* Effect.addFinalizer(() => Queue.end(inbox));
        const published = yield* handle.stdout.pipe(
            Stream.mapAccum(() => Buffer.alloc(0), frames),
            Stream.toQueue({ capacity: 'unbounded' }),
        );
        return Effect.fnUntraced(function* (file: string) {
            const target = join(root, file);
            const uri = pathToFileURL(target).href;
            const text = yield* fs.readFileString(target);
            const version = MutableRef.incrementAndGet(versions);
            yield* Queue.offer(inbox, framed('textDocument/didOpen', { textDocument: { uri, languageId: Includes.language(file), version, text } }));
            return yield* Effect.repeat(Queue.take(published), { until: ({ params }) => params.version === version && located(fileURLToPath(params.uri)) === file }).pipe(
                Effect.ensuring(Queue.offer(inbox, framed('textDocument/didClose', { textDocument: { uri } }))),
                Pull.catchDone(() => NxError.of({ _tag: 'Missing', expected: 'diagnostics from clangd' }, file)),
            );
        });
    });

    const workers = yield* Pool.makeWithTTL({ acquire: ScopedCache.make({ capacity: 1, lookup: openWorker }), min: 0, max: parallel, timeToLive: Duration.infinity });

    const diagnosed = Effect.fnUntraced(function* (file: string, config?: string) {
        const directory = UndefinedOr.map(config, (path) => dirname(resolve(root, path)));
        const { params } = yield* Pool.use(workers, (worker) =>
            ScopedCache.get(worker, directory).pipe(
                Effect.flatMap((read) => read(file)),
                Effect.onError(() => Pool.invalidate(workers, worker)),
            ),
        );
        return params.diagnostics
            .flatMap(({ range: { start }, severity = 1, code, message, relatedInformation = [] }) => [
                `${file}:${start.line + 1}:${start.character + 1}: ${LEVELS[severity - 1] ?? 'hint'}: ${message}${UndefinedOr.map(code, (value) => ` [${value}]`) ?? ''}\n`,
                ...relatedInformation.map((related) => {
                    const { uri, range } = related.location;
                    return `${located(fileURLToPath(uri))}:${range.start.line + 1}:${range.start.character + 1}: notice: ${related.message}\n`;
                }),
            ])
            .join('');
    });

    return {
        files: Array.dedupe([...listed.split('\0'), ...shaders]).filter((file) => file !== '' && NxWorkspace.isContained(file) && existsSync(join(root, file))),
        diagnose: Effect.fnUntraced(function* (file: string) {
            const configs = NxWorkspace.ancestors(file)
                .flatMap((folder) => ['.clangd', '.clang-tidy', 'compile_flags.txt'].map((name) => posix.join(folder, name)))
                .filter((at) => existsSync(join(root, at)));
            const canonical = commands.has(file) ? file : located(yield* fs.realPath(join(root, file)));
            const rows = commands.get(canonical);
            const config = UndefinedOr.match(rows, { onUndefined: () => configs.find((path) => basename(path) === 'compile_flags.txt'), onDefined: () => database });
            const invocation = yield* UndefinedOr.match(rows, {
                onUndefined: () => Effect.when(standalone(file, config), Effect.succeed(config !== undefined || database === undefined)).pipe(Effect.orElseSucceed(() => Option.none())),
                onDefined: (candidates) => Array.match(candidates, { onEmpty: () => Effect.succeedNone, onNonEmpty: ([first]) => invocationOf(first) }),
            });
            const read = diagnosed(file, config);
            const report = yield* Option.match(invocation, {
                onNone: () => Effect.map(read, (text) => ({ text, reused: false })),
                onSome: ({ directory, flags }) =>
                    getOrCompute(hashObject([identity, file, configs, located(directory), flags.map(normalized)]), () =>
                        Effect.gen(function* () {
                            const text = yield* read;
                            const paths = yield* scan(directory, flags);
                            const files = paths.pipe(
                                Option.filter((dependencies) => dependencies.includes(file) || dependencies.includes(canonical)),
                                Option.map((dependencies) => Array.dedupe([file, ...dependencies, ...configs])),
                            );
                            return { text, failed: text !== '', files };
                        }),
                    ),
            });
            return { file, text: report.text, reused: report.reused };
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clangd };
