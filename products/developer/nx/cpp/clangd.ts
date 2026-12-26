import { Buffer } from 'node:buffer';
import { existsSync } from 'node:fs';
import { basename, delimiter, dirname, extname, join, posix, resolve, sep } from 'node:path';
import process from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProcessInheritance } from '@rasm/process/inheritance';
import { runProcess } from '@rasm/process/run';
import { Array, Clock, Effect, FileSystem, Match, Option, Predicate, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { ChildProcess } from 'effect/process';
import { ContentStore } from '#/content-store';
import { Includes } from '#/includes';

// --- [VALUES] --------------------------------------------------------------------------

const LEVELS = ['error', 'warning', 'notice', 'hint'] as const;
const FRAME = /Content-Length: \d+\r\n\r\n/v;
const DRIVER = [import.meta.url, import.meta.resolve('#/includes')].map((url) => hashFile(fileURLToPath(url)));

// --- [TYPES] ---------------------------------------------------------------------------

const Source = Struct.Record(['directory', 'file'], Schema.String);
const Commands = Schema.fromJsonString(Schema.Array(Schema.Union([Schema.Struct({ ...Source, arguments: Schema.NonEmptyArray(Schema.String) }), Schema.Struct({ ...Source, command: Schema.String })])));
const Dependencies = Schema.Struct({ 'file-deps': Schema.Array(Schema.String) });
const Scan = Schema.fromJsonString(Schema.Struct({ modules: Schema.Array(Dependencies), 'translation-units': Schema.NonEmptyArray(Schema.Struct({ commands: Schema.NonEmptyArray(Dependencies) })) }));
const Position = Schema.Struct({ start: Schema.Struct({ line: Schema.Int, character: Schema.Int }) });
const Published = Schema.fromJsonString(
    Schema.Struct({
        method: Schema.Literal('textDocument/publishDiagnostics'),
        params: Schema.Struct({
            uri: Schema.String,
            version: Schema.optionalKey(Schema.Int),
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
const framed = (method: string, params: object, id?: number) => {
    const body = encodeJson({ jsonrpc: '2.0', method, params, ...(id !== undefined && { id }) });
    return `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`;
};

const Clangd = Effect.fnUntraced(function* (root: string, database?: string) {
    const fs = yield* FileSystem.FileSystem;
    const { seat, remember } = yield* ContentStore(root);
    const { stdout } = yield* runProcess(['clangd', '--version'], { cwd: root });
    const { stdout: listed } = yield* runProcess(['git', 'ls-files', '-coz', '--exclude-standard', '--', ...Includes.extensions.map((extension) => `*.${extension}`)], { cwd: root });
    const { roots, located } = new Includes({ root });
    const workspace = new RegExp(`(?:${roots.map(RegExp.escape).join('|')})(?=[${RegExp.escape(sep + delimiter)}="']|$)`, 'gv');
    const normalized = (word: string) => word.split(workspace);
    const identity = [DRIVER, stdout, [...Includes.environment, 'CMAKE_SYSTEM_ENVIRONMENT_ID', 'SDKROOT', 'DEVELOPER_DIR', 'TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET'].map((name) => UndefinedOr.map(process.env[name], normalized))];
    const entries = yield* UndefinedOr.match(database, { onUndefined: () => Effect.succeed([]), onDefined: (path) => NxWorkspace.decodeFile(Commands, path, { root }) });
    const commands = Map.groupBy(entries, ({ directory, file }) => located(resolve(root, directory, file)));
    const shaders = commands.keys().filter((file) => extname(file) === '.metal');
    const compiler = yield* Effect.cached(Effect.map(runProcess(['clang', '-print-prog-name=clang'], { cwd: root }), (result) => result.stdout.trim()));
    const standalone = Effect.fnUntraced(function* (file: string, config?: string) {
        const text = yield* UndefinedOr.match(config, { onUndefined: () => Effect.succeed(''), onDefined: (path) => fs.readFileString(join(root, path)) });
        const flags = Array.fromIterable(String.linesIterator(text)).map(String.trim).filter(String.isNonEmpty);
        return { directory: dirname(join(root, config ?? file)), flags: [yield* compiler, ...flags, '-c', join(root, file)] };
    });
    const scan = Effect.fnUntraced(function* (directory: string, flags: readonly string[]) {
        const result = yield* runProcess(['nice', 'clang-scan-deps', '-j', '1', '-format=experimental-full', '--', ...flags], { cwd: directory });
        const report = yield* decodeScan(result.stdout);
        const inputs = [...report.modules, ...report['translation-units'].flatMap(Struct.get('commands'))];
        return Array.dedupe(inputs.flatMap(Struct.get('file-deps')).filter((path) => !NxWorkspace.isStorePath(path)).map((path) => located(resolve(directory, path))));
    }, Effect.option);

    const diagnosed = Effect.fnUntraced(function* (file: string, config?: string) {
        const uri = pathToFileURL(join(root, file)).href;
        const source = yield* fs.readFileString(join(root, file));
        const opening = [
            framed('initialize', { processId: null, rootUri: pathToFileURL(root).href, capabilities: { textDocument: { publishDiagnostics: { relatedInformation: true } } } }, 1),
            framed('initialized', {}),
            framed('textDocument/didOpen', { textDocument: { uri, languageId: Includes.language(file), version: 1, text: source } }),
        ].join('');
        const databases = Array.fromNullishOr(config).map((path) => `--compile-commands-dir=${dirname(resolve(root, path))}`);
        const handle = yield* ChildProcess.make('nice', ['clangd', ...databases, '--query-driver=/usr/bin/clang', '-j=1', '--background-index=false', '--pch-storage=memory', '--log=error'], {
            cwd: root,
            stdin: Stream.concat(Stream.encodeText(Stream.make(opening)), Stream.never),
            stderr: 'ignore',
            extendEnv: true,
            forceKillAfter: '100 millis',
        }).pipe(Effect.provide(ProcessInheritance.layer()));
        const { params } = yield* handle.stdout.pipe(
            Stream.decodeText,
            Stream.scan(
                () => '',
                (told, piece) => told + piece,
            ),
            Stream.flatMap((told) => Stream.fromIterable(Array.getSomes(told.split(FRAME).map((body) => decodePublished(body))))),
            Stream.filter(({ params: { uri: at, version } }) => located(fileURLToPath(at)) === file && (version === undefined || version === 1)),
            Stream.runHead,
            Effect.flatMap((published) => Effect.fromOption(published, () => NxError.of({ _tag: 'Missing', expected: 'diagnostics from clangd' }, file))),
        );
        return params.diagnostics
            .flatMap(({ range: { start }, severity = 1, code, message, relatedInformation = [] }) => [
                `${file}:${start.line + 1}:${start.character + 1}: ${LEVELS[severity - 1] ?? 'hint'}: ${message}${UndefinedOr.map(code, (value) => ` [${value}]`) ?? ''}\n`,
                ...relatedInformation.map(
                    ({
                        location: {
                            uri: at,
                            range: { start: place },
                        },
                        message: detail,
                    }) => `${located(fileURLToPath(at))}:${place.line + 1}:${place.character + 1}: notice: ${detail}\n`,
                ),
            ])
            .join('');
    }, Effect.scoped);

    return {
        files: Array.dedupe([...listed.split('\0'), ...shaders]).filter((file) => file !== '' && NxWorkspace.isContained(file) && existsSync(join(root, file))),
        diagnose: Effect.fnUntraced(function* (file: string) {
            const configs = NxWorkspace.ancestors(file)
                .flatMap((folder) => ['.clangd', '.clang-tidy', 'compile_flags.txt'].map((name) => posix.join(folder, name)))
                .filter((at) => existsSync(join(root, at)));
            const rows = commands.get(file);
            const config = UndefinedOr.match(rows, { onUndefined: () => configs.find((path) => basename(path) === 'compile_flags.txt'), onDefined: () => database });
            const invocation = yield* UndefinedOr.match(rows, {
                onUndefined: () => Effect.when(standalone(file, config), Effect.succeed(config !== undefined || database === undefined)).pipe(Effect.orElseSucceed(() => Option.none())),
                onDefined: (candidates) => Option.liftPredicate(candidates, Predicate.isTupleOf(1)).pipe(
                    Option.map(([row]) => Match.value(row).pipe(
                        Match.when({ command: Match.string }, ({ command }) => Includes.parse(command)),
                        Match.orElse((entry) => Effect.succeed(entry.arguments)),
                        Effect.map((flags: readonly string[]) => ({ directory: resolve(root, row.directory), flags })),
                    )),
                    Effect.transposeOption,
                    Effect.orElseSucceed(() => Option.none()),
                ),
            });
            const read = diagnosed(file, config);
            const report = yield* Option.match(invocation, {
                onNone: () => Effect.map(seat(read), (text) => ({ text, reused: false })),
                onSome: ({ directory, flags }) => remember(hashObject([identity, file, configs, located(directory), flags.map(normalized)]), () =>
                    seat(Effect.gen(function* () {
                        const started = yield* Clock.currentTimeMillis;
                        const text = yield* read;
                        const paths = yield* scan(directory, flags);
                        const files = paths.pipe(Option.filter((dependencies) => dependencies.includes(file)), Option.map((dependencies) => [...dependencies, ...configs]));
                        return { started, text, failed: text !== '', files };
                    })),
                ),
            });
            return { file, text: report.text, reused: report.reused };
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clangd };
