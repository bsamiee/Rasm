import { Cache, Cause, Context, Duration, Effect, Equal, Exit, FileSystem, flow, Function, Layer, Match, Option, UndefinedOr } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { createSourceIndex, type DblQuoted, ErrorCode, ParseError, type ShParserOptions, type ShPrinterOptions, type Word } from 'sh-syntax';
import type { Processor } from 'sh-syntax/sync';
import { analyze } from '#/analysis/analyze';
import { ShellError } from '#/errors';
import { Scope } from '#/evaluation/scope';
import { lookup } from '#/programs/lookup';
import type { Usage } from '#/programs/usage';
import { Dialect } from '#/syntax/dialect';
import { Editor } from '#/syntax/editor';
import { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [TYPES] ---------------------------------------------------------------------------

class Shell extends Context.Service<Shell>()('@rasm/shell/shell', {
    make: Effect.fnUntraced(function* ({ processor, programs: rows = [] }: { readonly processor: Processor; readonly programs?: readonly (typeof Usage.Encoded)[] }) {
        const [fs, spawner, programs] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner, lookup(rows)]);
        const classify = (dialect: Dialect, source: string) => (cause: unknown) =>
            Match.value(cause).pipe(
                Match.when(Match.instanceOf(ParseError), (error) => ShellError.of({ _tag: 'Syntax', offset: Option.map(Option.fromUndefinedOr(error.pos), ({ offset }) => createSourceIndex(source)(offset)), incomplete: error.incomplete }, dialect.binary, error)),
                Match.when({ code: ErrorCode.Language }, (error) => ShellError.of({ _tag: 'Dialect' }, dialect.binary, error)),
                Match.orElse((error) => ShellError.of({ _tag: 'Unavailable' }, dialect.binary, error)),
            );
        const read = (source: string, dialect: Dialect, options: ShParserOptions = {}) => Effect.try({ try: () => processor(source, { ...options, variant: dialect.variant }), catch: classify(dialect, source) });
        const split = (node: Word | DblQuoted): Option.Option<Word> => {
            const braced = node.parts.some((part) => part.type === 'Lit' && part.value.includes('{'));
            const { changed = false, word } = braced ? processor.splitBraces({ type: 'Word', start: node.start, end: node.end, parts: node.parts }) : {};
            return changed ? Option.fromUndefinedOr(word) : Option.none();
        };
        const detect = flow(Dialect.probe(read), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
        const dialects = yield* Cache.makeWith(detect, { capacity: Infinity, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
        const services = {
            programs,
            parse: (source: string, dialect: Dialect) => assemble({ source, redacted: [] }, Scope.start({ dialect })),
            probe: (shell: string, environment: Dialect['environment']) => dialects.pipe(Cache.get({ shell, environment }), Effect.option),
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
        const assemble = Effect.fnUntraced(function* (text: Pick<Script, 'source' | 'redacted'>, scope: Scope, options?: ShParserOptions): Effect.fn.Return<Script, ShellError> {
            const tree = Tree.index(text.source, yield* read(text.source, scope.dialect, options));
            const invocations = yield* Effect.cachedWithTTL(
                Effect.suspend(() => analyze(script, services)),
                (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
            );
            const script: Script = Equal.byReferenceUnsafe(new Script({ source: text.source, redacted: text.redacted, scope, tree, split: Function.memoize(split), invocations }));
            return script;
        });
        return {
            dialect: Effect.fn('Shell.dialect')(detect),
            parse: Effect.fn('Shell.parse')(function* (source: string, { dialect, cwd, operands, recoverErrors = 0 }: { readonly dialect: Dialect; readonly cwd?: string; readonly operands?: readonly string[]; readonly recoverErrors?: number }) {
                const resolve = (path: string | undefined) => UndefinedOr.match(path, { onUndefined: () => Effect.succeedNone, onDefined: (held) => Effect.option(fs.realPath(held)) });
                const logical = dialect.environment['PWD'];
                const [physical, linked] = yield* Effect.all([resolve(cwd), cwd === undefined ? Effect.succeedNone : resolve(logical)], { concurrency: 'unbounded' });
                const pwd = Option.isSome(physical) && Equal.equals(physical, linked) ? Option.fromUndefinedOr(logical) : physical;
                return yield* assemble({ source, redacted: [] }, Scope.start({ dialect, pwd, ...(operands !== undefined && { operands }) }), { recoverErrors });
            }),
            script: (at: Dialect | Script) => {
                const [dialect, origin] = at instanceof Script ? [at.dialect, Option.some(at)] : [at, Option.none<Script>()];
                return Effect.fn('Shell.script')(function* (strings: TemplateStringsArray, ...expressions: Parameters<typeof Editor.interpolate>[2]) {
                    return yield* assemble(yield* Editor.interpolate({ read: (source) => services.parse(source, dialect), programs, origin }, strings, expressions), Scope.start({ dialect }));
                });
            },
            edit: Effect.fn('Shell.edit')(function* (script: Script, edits: (editor: Editor, within: (nested: Script) => Editor) => readonly ReturnType<Editor['replace']>[]) {
                const editor = new Editor(script, programs);
                return yield* assemble(yield* editor.apply(...edits(editor, (nested) => new Editor(nested, programs))), script.scope);
            }),
            format: Effect.fn('Shell.format')(function* (script: Script, options: ShPrinterOptions = {}) {
                const { source, redacted, dialect, scope } = script;
                const printed = yield* Effect.try({ try: () => processor(source, { ...options, variant: dialect.variant, print: true }), catch: classify(dialect, source) });
                return yield* assemble({ source: printed, redacted: redacted.slice(0, 1).map(({ shown }) => ({ start: 0, end: printed.length, shown })) }, scope);
            }),
        } as const;
    }),
}) {
    static readonly layer = (options: Parameters<typeof Shell.make>[0]) => Layer.effect(Shell, Shell.make(options));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shell };
