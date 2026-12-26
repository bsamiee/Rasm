import { Buffer } from 'node:buffer';
import { existsSync } from 'node:fs';
import { join, posix, relative } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProcessInheritance } from '@rasm/process/inheritance';
import { runProcess } from '@rasm/process/run';
import { Array, type Cause, Clock, Effect, FileSystem, Match, MutableRef, Option, Pool, Queue, Schema, Stream, Struct } from 'effect';
import { ChildProcess } from 'effect/process';
import { ContentStore } from '#/content-store';
import { Includes } from '#/includes';

// --- [VALUES] --------------------------------------------------------------------------

const LANGUAGES = { h: 'c', c: 'c', hpp: 'cpp', cc: 'cpp', cpp: 'cpp', m: 'objective-c', mm: 'objective-cpp' } as const;
const LEVELS = ['error', 'warning', 'notice', 'hint'] as const;
const DATABASE = '.cache/.build/cmake/lint/compile_commands.json';
const HEADER_END = Buffer.from('\r\n\r\n');
const CONTENT_LENGTH = /content-length:\s*(?<length>\d+)/iv;
const SEARCH = /^-I(?<folder>.+)$/v;
const UNIT = /\.(?:[cmo]|cc|cpp|cxx|mm)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Commands = Schema.fromJsonString(Schema.Array(Schema.Struct({ directory: Schema.String, file: Schema.String, command: Schema.String })));
const Published = Schema.fromJsonString(
    Schema.Struct({
        method: Schema.Literal('textDocument/publishDiagnostics'),
        params: Schema.Struct({
            uri: Schema.String,
            version: Schema.optionalKey(Schema.Int),
            diagnostics: Schema.Array(Schema.Struct({ range: Schema.Struct({ start: Schema.Struct({ line: Schema.Int, character: Schema.Int }) }), severity: Schema.optionalKey(Schema.Int), code: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])), message: Schema.String })),
        }),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePublished = Schema.decodeUnknownOption(Published);
const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const framed = (method: string, params: object, id?: number) => {
    const body = encodeJson({ jsonrpc: '2.0', method, params, ...(id !== undefined && { id }) });
    return `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`;
};
const extractFrames = (chunk: Buffer, acc: readonly (typeof Published.Type)[] = []): readonly [messages: readonly (typeof Published.Type)[], rest: Buffer] => {
    const end = chunk.indexOf(HEADER_END);
    const bodyStart = end + HEADER_END.length;
    const length = end === -1 ? undefined : CONTENT_LENGTH.exec(chunk.subarray(0, end).toString('ascii'))?.groups?.['length'];
    const bodyEnd = length === undefined ? -1 : bodyStart + globalThis.Number(length);
    return Match.value({ hasHeader: end !== -1, hasLength: length !== undefined, complete: chunk.length >= bodyEnd }).pipe(
        Match.when({ hasHeader: false }, () => [acc, chunk] as const),
        Match.when({ hasLength: false }, () => extractFrames(chunk.subarray(bodyStart), acc)),
        Match.when({ complete: false }, () => [acc, chunk] as const),
        Match.orElse(() => extractFrames(chunk.subarray(bodyEnd), [...acc, ...Option.toArray(decodePublished(chunk.subarray(bodyStart, bodyEnd).toString('utf-8')))])),
    );
};

const Clangd = Effect.fnUntraced(function* (root: string, configured: string = root) {
    const fs = yield* FileSystem.FileSystem;
    const { seat, remember } = yield* ContentStore(root);
    const { stdout } = yield* runProcess(['clangd', '--version'], { cwd: root });
    const { stdout: listed } = yield* runProcess(['git', 'ls-files', '-co', '--exclude-standard', '--', ...Struct.keys(LANGUAGES).map((extension) => `*.${extension}`)], { cwd: root });
    const text = Option.getOrElse(yield* NxWorkspace.readOptional(join(configured, DATABASE)), () => '[]').replaceAll(new RegExp(`${RegExp.escape(configured)}/(?!\\.(?:artifacts|cache)/)`, 'gv'), `${root}/`);
    yield* configured === root ? Effect.void : Effect.andThen(fs.makeDirectory(join(root, DATABASE, '..'), { recursive: true }), fs.writeFileString(join(root, DATABASE), text));
    const commands = new Map((yield* NxWorkspace.decode(Commands, DATABASE)(text)).map(({ file, command }) => [relative(root, file), command.replaceAll(`${root}/`, '').replaceAll(`${configured}/`, '')] as const));
    const flags = Array.dedupe(
        commands
            .values()
            .flatMap((command) => command.split(' ').filter((word) => !UNIT.test(word)))
            .toArray(),
    ).toSorted();
    const search = flags.flatMap((flag) => SEARCH.exec(flag)?.groups?.['folder'] ?? []).filter(NxWorkspace.isContained);
    const includes = Includes(root);
    const opening = [framed('initialize', { processId: null, rootUri: pathToFileURL(root).href, capabilities: { textDocument: { publishDiagnostics: { relatedInformation: true } } } }, 1), framed('initialized', {})].join('');

    const openWorker = Effect.gen(function* () {
        const inbox = yield* Queue.unbounded<string, Cause.Done>();
        const published = yield* Queue.unbounded<typeof Published.Type, Cause.Done>();
        const versions = MutableRef.make(0);
        yield* Queue.offer(inbox, opening);
        const handle = yield* ChildProcess.make('nice', ['clangd', '--query-driver=/usr/bin/clang', '-j=1', '--background-index=false', '--pch-storage=memory', '--log=error'], { cwd: root, stdin: Stream.fromQueue(inbox).pipe(Stream.encodeText), stderr: 'ignore', extendEnv: true, forceKillAfter: '100 millis' }).pipe(
            Effect.provide(ProcessInheritance.layer()),
        );
        yield* Effect.addFinalizer(() => Queue.end(inbox));
        yield* handle.stdout.pipe(
            Stream.mapAccum(
                (): Buffer => Buffer.alloc(0),
                (held, piece) => {
                    const [messages, rest] = extractFrames(Buffer.concat([held, piece]));
                    return [rest, messages] as const;
                },
            ),
            Stream.runForEach((message) => Queue.offer(published, message)),
            Effect.tapCause(Effect.logError),
            Effect.ensuring(Queue.end(published)),
            Effect.forkScoped,
        );
        return {
            read: Effect.fnUntraced(function* (file: string) {
                const target = join(root, file);
                const uri = pathToFileURL(target).href;
                const source = yield* fs.readFileString(target);
                const languageId = Object.entries(LANGUAGES).find(([extension]) => file.endsWith(`.${extension}`))?.[1];
                const version = MutableRef.incrementAndGet(versions);
                yield* Queue.offer(inbox, framed('textDocument/didOpen', { textDocument: { uri, languageId, version, text: source } }));
                const { params } = yield* Effect.repeat(Queue.take(published), { until: ({ params: { uri: at, version: publishedVersion } }) => fileURLToPath(at) === target && publishedVersion === version }).pipe(
                    Effect.ensuring(Queue.offer(inbox, framed('textDocument/didClose', { textDocument: { uri } }))),
                    Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: 'diagnostics from clangd' }, file)),
                );
                return params.diagnostics.map(({ range: { start }, severity = 1, code, message }) => `${file}:${start.line + 1}:${start.character + 1}: ${LEVELS[severity - 1] ?? 'hint'}: ${message.split('\n', 1).join('')}${code === undefined ? '' : ` [${code}]`}\n`).join('');
            }),
        };
    });

    const workers = yield* Pool.make({ acquire: openWorker, size: ContentStore.places });
    const diagnosed = (file: string) => Pool.use(workers, (worker) => worker.read(file).pipe(Effect.onError(() => Pool.invalidate(workers, worker))));

    return {
        files: listed.split('\n').filter((file) => file !== '' && existsSync(join(root, file))),
        includes: (file: string) => includes(file, search),
        diagnose: (file: string) =>
            remember(hashObject([stdout, commands.get(file) ?? flags, file]), () =>
                Effect.map(seat(Effect.all([Clock.currentTimeMillis, diagnosed(file)])), ([started, found]) => ({
                    started,
                    text: found,
                    failed: found !== '',
                    files: Option.some([...includes(file, search), ...['.clangd', ...NxWorkspace.ancestors(file).map((folder) => posix.join(folder, '.clang-tidy'))].filter((at) => existsSync(join(root, at)))]),
                })),
            ).pipe(Effect.map(({ text: found, reused }) => ({ file, text: found, reused }))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clangd };
