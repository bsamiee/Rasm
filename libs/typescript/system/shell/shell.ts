import { Array, Cache, Combiner, Context, Duration, Effect, Equal, Exit, FileSystem, flow, Match, Option, pipe, Record, Schema, Tuple, UndefinedOr } from 'effect';
import { ChildProcessSpawner, type CommandLine } from 'effect/process';
import { createSourceIndex, type DblQuoted, ErrorCode, ParseError, ShSyntaxError, type Word, type WordPart } from 'sh-syntax';
import type { Processor } from 'sh-syntax/sync';
import { analyze } from '#/analysis/analyze';
import { ShellError } from '#/errors';
import { Scope } from '#/evaluation/scope';
import { Carapace } from '#/programs/carapace';
import { manifest } from '#/programs/catalog/manifest';
import { signatures } from '#/programs/signatures';
import { Usage } from '#/programs/usage';
import { Dialect } from '#/syntax/dialect';
import { Editor } from '#/syntax/editor';
import { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [TYPES] ---------------------------------------------------------------------------

class Shell extends Context.Service<Shell>()('@rasm/shell/shell', {
    make: Effect.fnUntraced(function* (facts: { readonly processor: Processor; readonly programs?: readonly (typeof Usage.Encoded)[] }) {
        const [fs, spawner] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
        const named = pipe(
            (yield* Effect.forEach([...signatures, ...(facts.programs ?? [])], (row) => decodeUsage(row))).flatMap((row) => Array.cartesian([row.name, ...row.aliases], [row])),
            Array.groupBy(Tuple.get(0)),
            Record.map(flow(Array.map(Tuple.get(1)), (group) => group.reduce(merging.combine))),
        );
        const installed = yield* Carapace.installed.pipe(
            Effect.map((found) => Option.map(found, (release) => ({ completers: release.completers, isBundled: release.version === manifest.version && Equal.equals(Carapace.groups(release), manifest.groups) }))),
            Effect.cachedWithTTL(cacheOnSuccess),
        );
        const bundled = (program: string) =>
            Record.get(manifest.programs, program).pipe(
                Option.flatMap((chunk) => Record.get(manifest.chunks[chunk], program)),
                Option.map(decodeUsage),
                Effect.transposeOption,
                Effect.orDie,
            );
        const usages = yield* Cache.makeWith(
            Effect.fnUntraced(
                function* (program: string) {
                    const known = yield* Option.match(yield* installed, {
                        onNone: () => Effect.map(bundled(program), Array.of),
                        onSome: ({ completers, isBundled }) =>
                            Option.match(Record.get(completers, program), {
                                onNone: () => Effect.succeed([]),
                                onSome: (variants) => Effect.zipWith(isBundled || variants.every(({ group }) => group === 'bridge') ? bundled(program) : Carapace.describe(program), Carapace.personal(variants), (builtin, added) => [builtin, ...added.map(Option.some)]),
                            }),
                    });
                    return Option.makeReducer(merging).combineAll([...known, Record.get(named, program)]);
                },
                Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
                Effect.provideService(FileSystem.FileSystem, fs),
            ),
            { capacity: Number.POSITIVE_INFINITY, timeToLive: cacheOnSuccess },
        );
        const programs = (program: string) => Cache.get(usages, program);
        const parse = (source: string, dialect: Dialect) =>
            Effect.try({
                try: () => facts.processor(source, { variant: dialect.variant }),
                catch: (cause) =>
                    Match.value(cause).pipe(
                        Match.when(Match.instanceOf(ParseError), (error) => ShellError.of({ _tag: 'Syntax', offset: Option.map(Option.fromUndefinedOr(error.pos), ({ offset }) => createSourceIndex(source)(offset)), incomplete: error.incomplete }, dialect.binary, error)),
                        Match.when(
                            (error: unknown) => error instanceof ShSyntaxError && error.code === ErrorCode.Language,
                            (error) => ShellError.of({ _tag: 'Dialect' }, dialect.binary, error),
                        ),
                        Match.orElse((error) => ShellError.of({ _tag: 'Host' }, dialect.binary, error)),
                    ),
            });
        const detect = flow(Dialect.probe(parse), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
        const dialects = yield* Cache.makeWith(detect, { capacity: Number.POSITIVE_INFINITY, timeToLive: cacheOnSuccess });
        const assemble = Effect.fnUntraced(function* (text: Pick<Script, 'source' | 'redacted'>, dialect: Dialect, scope: Scope): Effect.fn.Return<Script, ShellError> {
            const tree = Tree.index(text.source, yield* parse(text.source, dialect));
            const words = dialect.options.braceexpand ? tree.nodes('Word') : [];
            const braces = yield* Effect.try({
                try: () => {
                    const top = new Map(words.flatMap((word) => split(facts.processor, word, word)));
                    return new Map([...top, ...words.flatMap((word) => dialect.exposed((top.get(word) ?? word).parts)).flatMap(({ quoted }) => split(facts.processor, quoted, { type: 'Word', start: quoted.start, end: quoted.end, parts: quoted.parts }))]);
                },
                catch: ShellError.from({ _tag: 'Host' }, dialect.binary),
            });
            const invocations = yield* Effect.cachedWithTTL(
                Effect.suspend(() =>
                    analyze(script, {
                        parse: (source, held) => assemble({ source, redacted: [] }, held, Scope.start({ dialect: held, operands: [], pwd: Option.none() })),
                        programs,
                        probe: (shell, environment) => Cache.get(dialects, { shell, environment }).pipe(Effect.option),
                        read: (path) =>
                            fs.readFileString(path).pipe(
                                Effect.map((body) => (body.includes('\0') ? analyze.Reading.Opaque() : analyze.Reading.Text({ text: body }))),
                                Effect.catchReason(
                                    'PlatformError',
                                    'NotFound',
                                    () => Effect.succeed(analyze.Reading.Missing()),
                                    () => Effect.succeed(analyze.Reading.Opaque()),
                                ),
                            ),
                        directory: (path) =>
                            fs.stat(path).pipe(
                                Effect.map(({ type }) => type === 'Directory'),
                                Effect.orElseSucceed(() => false),
                            ),
                    }),
                ),
                cacheOnSuccess,
            );
            const script: Script = new Script({ source: text.source, redacted: text.redacted, dialect, scope, tree, braces, invocations });
            return script;
        });
        return {
            dialect: Effect.fn('Shell.dialect')(detect),
            read: Effect.fn('Shell.read')(function* (source: string, at: { readonly dialect: Dialect; readonly cwd?: string; readonly operands?: readonly string[] }) {
                const pwd = yield* UndefinedOr.match(at.cwd, {
                    onUndefined: () => Effect.succeedNone,
                    onDefined: Effect.fnUntraced(function* (cwd: string) {
                        const logical = Record.get(at.dialect.environment, 'PWD');
                        const [physical, resolved] = yield* Effect.all(
                            [
                                Effect.option(fs.realPath(cwd)),
                                logical.pipe(
                                    Option.map((path) => Effect.option(fs.realPath(path))),
                                    Effect.transposeOption,
                                    Effect.map(Option.flatten),
                                ),
                            ],
                            { concurrency: 'unbounded' },
                        );
                        return Option.isSome(physical) && Equal.equals(physical, resolved) && Option.isSome(logical) ? logical : physical;
                    }),
                });
                return yield* assemble({ source, redacted: [] }, at.dialect, Scope.start({ dialect: at.dialect, operands: at.operands ?? [], pwd }));
            }),
            edit: Effect.fn('Shell.edit')(function* (script: Script, edits: (editor: Editor, within: (nested: Script) => Editor) => readonly ReturnType<Editor['replace']>[]) {
                const editor = new Editor(script, programs);
                return yield* assemble(yield* editor.apply(...edits(editor, (nested) => new Editor(nested, programs))), script.dialect, script.scope);
            }),
            script: (at: Dialect | Script) =>
                Effect.fn('Shell.script')(function* (strings: TemplateStringsArray, ...holes: readonly (CommandLine.TemplateExpression | Word | WordPart)[]) {
                    const [dialect, origin] = at instanceof Script ? [at.dialect, Option.some(at)] : [at, Option.none<Script>()];
                    return yield* assemble(yield* Editor.interpolate({ parse: (source) => parse(source, dialect), programs, dialect, origin }, strings, holes), dialect, Scope.start({ dialect, operands: [], pwd: Option.none() }));
                }),
        } as const;
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeUsage = Schema.decodeUnknownEffect(Usage);
const cacheOnSuccess = <A, E>(exit: Exit.Exit<A, E>): Duration.Input => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);
const merging = Combiner.make((base: Usage, over: Usage) => base.merge(over));

const split = (processor: Processor, node: Word | DblQuoted, word: Word): readonly (readonly [Word | DblQuoted, Word])[] =>
    Option.liftPredicate(word, ({ parts }) => parts.some((part) => part.type === 'Lit' && part.value.includes('{'))).pipe(
        Option.map((target) => processor.splitBraces(target)),
        Option.filter(({ changed }) => changed),
        Option.map((expanded) => [node, expanded.word] as const),
        Option.toArray,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shell };
