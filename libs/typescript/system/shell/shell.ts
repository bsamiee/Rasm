import { Cache, Cause, Context, Duration, Effect, Equal, Exit, FileSystem, flow, Function, Layer, Match, Option, Result, Stream, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { createSourceIndex, type DblQuoted, ErrorCode, ParseError, type ShParserOptions, type Word } from 'sh-syntax';
import type { Processor } from 'sh-syntax/sync';
import { analyze } from '#/analysis/analyze';
import { ShellError } from '#/errors';
import { Scope } from '#/evaluation/scope';
import type { Usage } from '#/programs/usage';
import { makeUsageLookup } from '#/programs/usage-lookup';
import { Dialect } from '#/syntax/dialect';
import { Editor } from '#/syntax/editor';
import { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Request = Pick<ShParserOptions, 'recoverErrors' | 'stopAt'> & { readonly dialect: Dialect; readonly cwd?: string; readonly operands?: readonly string[] };

class Shell extends Context.Service<Shell>()('@rasm/shell/shell', {
    make: Effect.fnUntraced(function* ({ processor, programs = [], maxLoopedCommands = 1024 }: { readonly processor: Processor; readonly programs?: readonly (typeof Usage.Encoded)[]; readonly maxLoopedCommands?: number }) {
        const [fs, spawner, findUsage] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner, makeUsageLookup(programs)]);
        const attempt = <A>(dialect: Dialect, source: string, work: () => A) =>
            Effect.try({
                try: work,
                catch: (cause) =>
                    Match.value(cause).pipe(
                        Match.when(Match.instanceOf(ParseError), (error) => ShellError.of({ _tag: 'Syntax', offset: Option.map(Option.fromUndefinedOr(error.pos), ({ offset }) => createSourceIndex(source)(offset)), incomplete: error.incomplete }, dialect.binary, error)),
                        Match.when({ code: ErrorCode.Language }, (error) => ShellError.of({ _tag: 'Dialect' }, dialect.binary, error)),
                        Match.orElse((error) => ShellError.of({ _tag: 'Unavailable' }, dialect.binary, error)),
                    ),
            });
        const split = (node: Word | DblQuoted): Option.Option<Word> => {
            const isBraced = node.parts.some((part) => part.type === 'Lit' && part.value.includes('{'));
            const { changed = false, word } = isBraced ? processor.splitBraces({ type: 'Word', start: node.start, end: node.end, parts: node.parts }) : {};
            return changed ? Option.fromUndefinedOr(word) : Option.none();
        };
        const detect = flow(
            Dialect.probe((source, dialect) => attempt(dialect, source, () => processor(source, { variant: dialect.variant }))),
            Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
        );
        const timeToLiveOf = <A, E>(exit: Exit.Exit<A, E>) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);
        const dialects = yield* Cache.makeWith(detect, { capacity: Infinity, timeToLive: timeToLiveOf });
        const services = {
            findUsage,
            maxLoopedCommands,
            parse: (source: string, dialect: Dialect) => assemble({ source, redacted: [] }, Scope.start({ dialect })),
            probe: (binary: string, environment: Dialect['environment']) => Effect.option(Cache.get(dialects, { binary, environment })),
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
        const assemble = Effect.fnUntraced(function* (text: Pick<Script, 'source' | 'redacted'>, scope: Scope, { recoverErrors = 0, stopAt }: Pick<ShParserOptions, 'recoverErrors' | 'stopAt'> = {}): Effect.fn.Return<Script, ShellError> {
            const { dialect } = scope;
            const syntax = yield* attempt(dialect, text.source, () => processor(text.source, { variant: dialect.variant, recoverErrors, ...(stopAt !== undefined && { stopAt }) }));
            const stop = stopAt === undefined ? -1 : text.source.indexOf(stopAt, createSourceIndex(text.source)(syntax.end));
            const source = stop === -1 ? text.source : text.source.slice(0, stop);
            const analysis = yield* Effect.cachedWithTTL(
                Effect.suspend(() => analyze(script, services)),
                timeToLiveOf,
            );
            const script: Script = Equal.byReferenceUnsafe(
                new Script({
                    ...text,
                    source,
                    scope,
                    tree: Tree.index(source, syntax),
                    split: Function.memoize(split),
                    invocations: Effect.map(analysis, ({ invocations }) => invocations),
                    after: Effect.map(analysis, ({ after }) => after),
                    edit: Effect.fn('Script.edit')(function* (edits) {
                        const changes = yield* Effect.fromResult(Result.all(edits(new Editor({ script }))));
                        return yield* Editor.settle(script, changes.flat(), { assemble: (edited) => assemble(edited, scope), findUsage });
                    }),
                    format: Effect.fn('Script.format')(function* (options = {}) {
                        const printed = yield* attempt(dialect, source, () => processor(source, { ...options, variant: dialect.variant, print: true }));
                        return yield* assemble({ source: printed, redacted: text.redacted.slice(0, 1).map(({ shown }) => ({ start: 0, end: printed.length, shown })) }, scope);
                    }),
                }),
            );
            return script;
        });
        const start = Effect.fnUntraced(function* ({ dialect, cwd, operands = [] }: Request) {
            const resolve = (path: string | undefined) => Effect.option(Effect.flatMap(Effect.fromNullishOr(path), fs.realPath));
            const logical = dialect.environment['PWD'];
            const [physical, linked] = yield* Effect.all([resolve(cwd), cwd === undefined ? Effect.succeedNone : resolve(logical)], { concurrency: 'unbounded' });
            return Scope.start({ dialect, operands, pwd: Option.isSome(physical) && Equal.equals(physical, linked) ? Option.fromUndefinedOr(logical) : physical });
        });
        return {
            probeDialect: Effect.fn('Shell.probeDialect')((request: Parameters<typeof detect>[0]) => (request.startupFile === undefined && request.timeout === undefined ? Cache.get(dialects, request) : detect(request))),
            usage: Effect.fn('Shell.usage')(findUsage),
            parse: Effect.fn('Shell.parse')(function* (source: string, request: Request) {
                return yield* assemble({ source, redacted: [] }, yield* start(request), request);
            }),
            parseStream: <E, R>(chunks: Stream.Stream<string, E, R>, request: Request): Stream.Stream<Result.Result<Script, ShellError>, E | ShellError, R> =>
                Stream.unwrap(
                    Effect.map(start(request), (first) => {
                        const parser = processor.createInteractiveParser({ variant: request.dialect.variant });
                        const read = Effect.fnUntraced(function* ({ pending, scope }: { readonly pending: string; readonly scope: Scope }, chunk: Option.Option<string>) {
                            const text = `${pending}${Option.getOrElse(chunk, () => '')}`;
                            const rest = yield* Option.match(chunk, { onNone: () => Effect.succeed(''), onSome: (written) => attempt(request.dialect, text, () => parser.write(written).remaining) }).pipe(Effect.result);
                            const script = yield* Effect.fromResult(rest).pipe(
                                Effect.flatMap(({ length }) => assemble({ source: text.slice(0, text.length - length), redacted: [] }, scope)),
                                Effect.result,
                            );
                            const after = yield* Result.match(script, { onFailure: () => Effect.succeedSome(scope), onSuccess: Struct.get('after') });
                            yield* Result.isFailure(rest) ? Effect.sync(() => parser.reset()) : Effect.void;
                            const hasCommands = Result.match(script, { onFailure: Function.constTrue, onSuccess: ({ tree }) => tree.syntax.stmts.length > 0 });
                            return [{ pending: Result.getOrElse(rest, () => ''), scope: Option.getOrElse(after, () => scope) }, hasCommands ? [{ script, isLast: Option.isNone(after) }] : []] as const;
                        });
                        return chunks.pipe(
                            Stream.map(Option.some),
                            Stream.concat(Stream.succeed(Option.none<string>())),
                            Stream.mapAccumEffect(() => ({ pending: '', scope: first }), read),
                            Stream.takeUntil(Struct.get('isLast')),
                            Stream.map(Struct.get('script')),
                        );
                    }),
                ),
            script: (base: Dialect | Script) => {
                const [dialect, origin] = base instanceof Script ? [base.dialect, Option.some(base)] : [base, Option.none<Script>()];
                const host = { assemble: (text: Pick<Script, 'source' | 'redacted'>) => assemble(text, Scope.start({ dialect })), findUsage };
                return Effect.fn('Shell.script')((strings: TemplateStringsArray, ...expressions: Parameters<typeof Editor.interpolate>[3]) => Editor.interpolate(host, origin, strings, expressions));
            },
        } as const;
    }),
}) {
    static readonly layer = (options: Parameters<typeof Shell.make>[0]) => Layer.effect(Shell, Shell.make(options));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shell };
