import { Array, Cache, Combiner, Context, Duration, Effect, Equal, Exit, FileSystem, flow, Match, Option, pipe, Record, Schema, Struct, Tuple, UndefinedOr } from 'effect';
import { ChildProcessSpawner, type CommandLine } from 'effect/process';
import { createSourceIndex, type DblQuoted, ErrorCode, ParseError, ShSyntaxError, type Word, type WordPart } from 'sh-syntax';
import type { Processor } from 'sh-syntax/sync';
import { analyze } from '#/analysis/analyze';
import { ShellError } from '#/errors';
import { Scope } from '#/evaluation/scope';
import { Carapace } from '#/programs/carapace';
import { signatures } from '#/programs/signatures';
import { Usage } from '#/programs/usage';
import { Dialect } from '#/syntax/dialect';
import { Editor } from '#/syntax/editor';
import { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [SERVICES] ------------------------------------------------------------------------

class Shell extends Context.Service<Shell>()('@rasm/shell/shell', {
    make: Effect.fnUntraced(function* (facts: { readonly processor: Processor; readonly programs?: readonly (typeof Usage.Encoded)[] }) {
        const [fs, spawner] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
        const catalog = yield* Effect.cached(
            Effect.flatMap(
                Effect.promise(() => import('#/programs/catalog/manifest')),
                ({ manifest }) => Effect.map(Effect.all(Record.map(manifest.chunks, (load) => Effect.cached(Effect.map(Effect.promise(load), Struct.get('default'))))), (chunks) => ({ ...manifest, chunks })),
            ),
        );
        const named = pipe(
            (yield* Effect.forEach([...signatures, ...(facts.programs ?? [])], (row) => Schema.decodeEffect(Usage)(row))).flatMap((row) => Array.cartesian([row.name, ...row.aliases], [row])),
            Array.groupBy(Tuple.get(0)),
            Record.map(flow(Array.map(Tuple.get(1)), (group) => group.reduce(merging.combine))),
        );
        const live = yield* Effect.all([Carapace.release, catalog], { concurrency: 'unbounded' }).pipe(
            Effect.map(([installed, { version, groups }]) => Option.filter(installed, (held) => held.version !== version || !Equal.equals(held.groups, groups))),
            Effect.cachedWithTTL(cacheOnSuccess),
        );
        const usages = yield* Cache.makeWith(
            Effect.fnUntraced(
                function* (program: string) {
                    const exported = yield* Option.match(yield* live, {
                        onSome: ({ completers }) => (Record.has(completers, program) ? Carapace.describe(program) : Effect.succeedNone),
                        onNone: () =>
                            Effect.flatMap(catalog, ({ chunks, programs }) =>
                                Option.match(Record.get(programs, program), {
                                    onNone: () => Effect.succeedNone,
                                    onSome: (chunk) => Effect.flatMap(chunks[chunk], flow(Record.get(program), Option.map(Schema.decodeUnknownEffect(Usage)), Effect.transposeOption, Effect.orDie)),
                                }),
                            ),
                    });
                    return Option.makeReducer(merging).combine(exported, Record.get(named, program));
                },
                Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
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
                        return logical.pipe(
                            Option.filter(() => Option.isSome(physical) && Equal.equals(physical, resolved)),
                            Option.orElse(() => physical),
                        );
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
