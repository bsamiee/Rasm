import { Cache, Cause, Context, Duration, Effect, Equal, Exit, FileSystem, flow, Function, Layer, Match, Option, Predicate, Result, Stream, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { createSourceIndex, type DblQuoted, ErrorCode, type File, isIncomplete, type ShParserOptions, type Word } from 'sh-syntax';
import type { Processor } from 'sh-syntax/sync';
import { analyze } from '#/analysis/analyze';
import { AnalysisContext } from '#/analysis/context';
import { ShellError } from '#/errors';
import { Scope } from '#/evaluation/scope';
import { lookup } from '#/programs/lookup';
import type { Usage } from '#/programs/usage';
import { Dialect } from '#/syntax/dialect';
import { Editor } from '#/syntax/editor';
import { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

const timeToLive = (exit: Exit.Exit<unknown, ShellError>) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);
const continued = /(?<!\\)(?:\\\\)*\\\r?\n$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type SyntaxOptions = Pick<ShParserOptions, 'recoverErrors' | 'stopAt'>;
type Request = SyntaxOptions & { readonly dialect: Dialect; readonly cwd?: string; readonly operands?: readonly string[] };
type Input = { readonly pending: string; readonly state: AnalysisContext['state'] };

class Shell extends Context.Service<Shell>()('@rasm/shell/shell', {
    make: Effect.fnUntraced(function* ({ processor, programs = [], maxLoopedCommands = 1024 }: { readonly processor: Processor; readonly programs?: readonly (typeof Usage.Encoded)[]; readonly maxLoopedCommands?: number }) {
        const [fs, spawner, findUsage] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner, lookup(programs, timeToLive)]);

        // --- [PARSING]

        const attempt = <A>({ binary }: Dialect, source: string, work: () => A) =>
            Effect.try({
                try: work,
                catch: (cause) =>
                    Match.value(cause).pipe(
                        Match.when({ code: ErrorCode.Parse }, () => {
                            const offset = Predicate.hasProperty(cause, 'pos') && Predicate.hasProperty(cause.pos, 'offset') && Predicate.isNumber(cause.pos.offset) ? Option.some(createSourceIndex(source)(cause.pos.offset)) : Option.none();
                            return ShellError.of({ _tag: 'Syntax', offset, incomplete: isIncomplete(cause) }, binary, cause);
                        }),
                        Match.when({ code: ErrorCode.Language }, () => ShellError.of({ _tag: 'Dialect' }, binary, cause)),
                        Match.orElse(() => ShellError.of({ _tag: 'Unavailable' }, binary, cause)),
                    ),
            });
        const split = (node: Word | DblQuoted): Option.Option<Word> => {
            const isBraced = node.parts.some((part) => part.type === 'Lit' && part.value.includes('{'));
            const { changed = false, word } = isBraced ? processor.splitBraces({ type: 'Word', start: node.start, end: node.end, parts: node.parts }) : {};
            return changed ? Option.fromUndefinedOr(word) : Option.none();
        };
        const parseSyntax = (source: string, dialect: Dialect, options?: SyntaxOptions) => attempt(dialect, source, () => processor(source, { ...options, variant: dialect.variant }));
        const detect = flow(Dialect.probe(parseSyntax), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
        const dialects = yield* Cache.makeWith(detect, { capacity: Infinity, timeToLive });
        const probeDialect = Effect.fn('Shell.probeDialect')((request: Parameters<typeof detect>[0]) => (request.startupFile === undefined && request.timeout === undefined ? Cache.get(dialects, request) : detect(request)));

        // --- [ANALYSIS]

        const services = {
            findUsage,
            maxLoopedCommands,
            parse: (source: string, dialect: Dialect) => assemble({ source, redacted: [] }, AnalysisContext.initial(Scope.start({ dialect, processor }))),
            probe: (binary: string, environment: Dialect['environment']) => Effect.option(probeDialect({ binary, environment })),
            read: (path: string) =>
                fs.readFileString(path).pipe(
                    Effect.map(Option.liftPredicate((body) => !body.includes('\0'))),
                    Effect.catchReason(
                        'PlatformError',
                        'NotFound',
                        () => Effect.fail(new Cause.NoSuchElementError()),
                        () => Effect.succeedNone,
                    ),
                ),
            directory: (path: string) =>
                fs.stat(path).pipe(
                    Effect.map(({ type }) => type === 'Directory'),
                    Effect.orElseSucceed(Function.constFalse),
                ),
        };

        // --- [SCRIPTS]

        class ParsedScript extends Script {
            readonly invocations: Script['invocations'];
            readonly after: Script['after'];
            readonly edit: Script['edit'];
            readonly format: Script['format'];

            constructor(text: Pick<Script, 'source' | 'redacted'>, tree: Tree, state: Input['state'], analysis: ReturnType<typeof analyze>) {
                const { scope } = state;
                const { dialect } = scope;
                super(text, tree, scope, split);
                this.invocations = Effect.map(analysis, Struct.get('invocations'));
                this.after = Effect.map(analysis, ({ after }) => Option.map(after, Struct.get('scope')));
                this.edit = Effect.fn('Script.edit')((edits: Parameters<Script['edit']>[0]) => Editor.apply(this, edits, { assemble: (edited) => assemble(edited, state), findUsage }));
                this.format = Effect.fn('Script.format')(function* (printing = {}) {
                    const printed = yield* attempt(dialect, text.source, () => processor(tree.syntax, { ...printing, variant: dialect.variant }));
                    return yield* assemble({ source: printed, redacted: text.redacted.slice(0, 1).map(({ secret }) => ({ start: 0, end: printed.length, secret })) }, state);
                });
            }
        }
        const prepare = Effect.fnUntraced(function* (text: Pick<Script, 'source' | 'redacted'>, state: Input['state'], options?: SyntaxOptions, parsed?: File): Effect.fn.Return<{ readonly script: Script; readonly after: Effect.Effect<Option.Option<Input['state']>, ShellError> }, ShellError> {
            const tree = Tree.index(text.source, parsed ?? (yield* parseSyntax(text.source, state.scope.dialect, options)));
            const word = options?.stopAt ?? '';
            const source = word !== '' && text.source.includes(word) ? prefix(text.source, tree, word) : text.source;
            const analysis = yield* Effect.cachedWithTTL(
                Effect.suspend(() => analyze(script, services, state)),
                timeToLive,
            );
            const script: Script = Equal.byReferenceUnsafe(new ParsedScript({ source, redacted: text.redacted }, tree, state, analysis));
            return { script, after: Effect.map(analysis, Struct.get('after')) };
        });
        const assemble = (text: Pick<Script, 'source' | 'redacted'>, state: Input['state'], options?: SyntaxOptions): Effect.Effect<Script, ShellError> => Effect.map(prepare(text, state, options), Struct.get('script'));
        const start = Effect.fnUntraced(function* ({ dialect, cwd, operands = [] }: Request) {
            const resolve = (path: string | undefined) => Effect.option(Effect.flatMap(Effect.fromNullishOr(path), fs.realPath));
            const logical = dialect.environment['PWD'];
            const [physical, linked] = yield* Effect.all([resolve(cwd), cwd === undefined ? Effect.succeedNone : resolve(logical)], { concurrency: 'unbounded' });
            return AnalysisContext.initial(Scope.start({ dialect, processor, operands, pwd: Option.isSome(physical) && Equal.equals(physical, linked) ? Option.fromUndefinedOr(logical) : physical }));
        });

        // --- [INTERACTIVE_INPUT]

        const parseStream = <E, R>(chunks: Stream.Stream<string, E, R>, request: Request): Stream.Stream<Result.Result<Script, ShellError>, E | ShellError, R> =>
            Stream.unwrap(
                Effect.map(start(request), (first) => {
                    const { dialect, stopAt = '', recoverErrors = 0 } = request;
                    const options = { stopAt, recoverErrors };
                    const line = (source: string) =>
                        attempt(dialect, source, () => processor.createInteractiveParser({ variant: dialect.variant, stopAt }).write(source)).pipe(
                            Effect.map(({ ast, incomplete }) => (incomplete ? undefined : ast)),
                            Effect.catchReason('ShellError', 'Syntax', (_, error) => (recoverErrors > 0 ? parseSyntax(source, dialect, options) : Effect.fail(error))),
                        );
                    const read = Effect.fnUntraced(function* ({ state, pending }: Input, part: string | undefined): Effect.fn.Return<readonly [Input, readonly (Result.Result<Script, ShellError> | undefined)[]], ShellError> {
                        const source = pending + (part ?? '');
                        const newline = part?.endsWith('\n') === true;
                        const continuation = newline && continued.test(source);
                        const boundary = part === undefined || (newline && !continuation);
                        const candidate = stopAt !== '' && source.includes(stopAt, Math.max(0, pending.length - stopAt.length + 1));
                        const fragment = candidate || (continuation && source.includes('#')) ? Effect.orElseSucceed(parseSyntax(source, dialect, { stopAt }), Function.constUndefined) : Effect.undefined;
                        const receive = boundary ? line(source) : fragment;
                        const finish = () => (source === '' ? Effect.undefined : parseSyntax(source, dialect, options));
                        const result = yield* Effect.result(part === undefined ? finish() : receive);
                        const syntax = Result.getOrUndefined(result);
                        const prepared = yield* syntax === undefined || (syntax.stmts.length === 0 && !candidate) ? Effect.undefined : prepare({ source, redacted: [] }, state, options, syntax);
                        const stopped = prepared !== undefined && prepared.script.source.length < source.length;
                        const tree = prepared?.script.tree;
                        const complete = boundary || (continuation && tree?.nodes('Comment').some((comment) => /^\r?\n$/v.test(source.slice(tree.end(comment)))) === true);
                        const ready = prepared !== undefined && (complete || stopped) && prepared.script.tree.syntax.stmts.length > 0;
                        const after = yield* ready ? prepared.after : Effect.succeedSome(state);
                        const emitted = ready ? [Result.succeed(prepared.script)] : [];
                        const events = Result.match(result, { onFailure: (failure) => [Result.fail(failure)], onSuccess: () => emitted });
                        const next = { state: Option.getOrElse(after, () => state), pending: complete && (syntax !== undefined || Result.isFailure(result)) ? '' : source };
                        return [next, stopped || Option.isNone(after) ? [...events, undefined] : events];
                    });
                    return chunks.pipe(
                        Stream.map((chunk) => chunk.split(/(?<=\n)/v)),
                        Stream.flattenIterable,
                        Stream.concat(Stream.succeed(undefined)),
                        Stream.mapAccumEffect(() => ({ state: first, pending: '' }), read),
                        Stream.takeWhile(Predicate.isNotUndefined),
                    );
                }),
            );

        return {
            probeDialect,
            usage: Effect.fn('Shell.usage')(findUsage),
            parse: Effect.fn('Shell.parse')(function* (source: string, request: Request) {
                return yield* assemble({ source, redacted: [] }, yield* start(request), Struct.pick(request, ['recoverErrors', 'stopAt']));
            }),
            parseStream,
            script: (base: Dialect | Script) => {
                const [dialect, origin] = base instanceof Script ? [base.dialect, Option.some(base)] : [base, Option.none<Script>()];
                const host = { assemble: (text: Pick<Script, 'source' | 'redacted'>) => assemble(text, AnalysisContext.initial(Scope.start({ dialect, processor }))), findUsage };
                return Effect.fn('Shell.script')((strings: TemplateStringsArray, ...expressions: Parameters<typeof Editor.interpolate>[3]) => Editor.interpolate(host, origin, strings, expressions));
            },
        } as const;
    }),
}) {
    static readonly layer = (options: Parameters<typeof Shell.make>[0]) => Layer.effect(Shell, Shell.make(options));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const prefix = (source: string, tree: Tree, word: string): string => {
    const end = tree.nodes().reduce((last, node) => {
        const close = node.type === 'Redirect' && node.closePos.line > 0 ? source.indexOf('\n', tree.sourceIndex(node.closePos.offset)) : -1;
        return Math.max(last, tree.sourceIndex(node.end), close);
    }, 0);
    const offset = end + (/^(?:[\t\n\r ]|\\\r?\n)*/v.exec(source.slice(end))?.[0].length ?? 0);
    return source.startsWith(word, offset) ? source.slice(0, offset) : source;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shell };
