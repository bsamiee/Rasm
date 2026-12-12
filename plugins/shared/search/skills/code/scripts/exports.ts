import { findPackageJSON } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, posix, relative, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { isExportDeclaration, isImportDeclaration, isVariableDeclaration, SyntaxKind } from '@typescript/native/ast';
import { API, type Checker, ModuleKind, type Symbol, SymbolFlags } from '@typescript/native/sync';
import { Array, Console, Effect, FileSystem, Match, Number, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = ['--module', 'nodenext', '--moduleResolution', 'nodenext', '--skipLibCheck', '--noEmit', '--types', ''] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Arguments = Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString]);
const Pattern = Schema.TemplateLiteralParser([Schema.String, '*', Schema.String]);
const Subpaths = Schema.Record(Schema.TemplateLiteral(['.', Schema.String]), Schema.Unknown);
const Manifest = Schema.fromJsonString(
    Schema.Struct({
        type: Schema.Union([Schema.Literal('module').transform(ModuleKind.ESNext), Schema.Literal('commonjs').transform(ModuleKind.CommonJS)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed('commonjs'))),
        exports: Schema.optionalKey(Schema.Unknown),
    }),
);

// --- [ERRORS] --------------------------------------------------------------------------

class ExportsError extends Schema.TaggedError<ExportsError, { readonly brand: unique symbol }>()('ExportsError', {
    reason: Schema.TaggedUnion({ Unresolved: {}, Empty: {} }),
    subject: Schema.String,
    message: Schema.String,
}) {
    static readonly of = (reason: ExportsError['reason'], subject: string) => () => ExportsError.make({ reason, subject, message: `${subject} ${String.toLowerCase(reason._tag)}` });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const leaves = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (leaf) => [leaf]),
        Match.when(Predicate.isIterable, (held) => Array.fromIterable(held).flatMap(leaves)),
        Match.when(Predicate.isObject, (held) => Record.values(held).flatMap(leaves)),
        Match.orElse(() => []),
    );
const firstLine = (text: string) => Array.findFirst(text.split('\n'), (line) => String.isNonEmpty(line.trim()));
const declarations = (symbol: Symbol) => Array.filterMap(symbol.declarations, (handle) => Result.fromOption(Option.fromUndefinedOr(handle.resolve()), () => handle.path));
const walk = (
    checker: Checker,
    { entry, label, module, ancestors }: { readonly entry: string; readonly label: string; readonly module: Symbol; readonly ancestors: ReadonlySet<string> },
): readonly { readonly entry: string; readonly label: string; readonly key: string; readonly summary: Option.Option<string>; readonly rows: readonly string[]; readonly unresolved: readonly string[] }[] =>
    Option.match(Array.head(module.declarations), {
        onNone: () => [],
        onSome: (handle) => {
            const [modules, members] = Array.partition(checker.getExportsOfModule(module), (each) => {
                const target = (each.flags & SymbolFlags.Alias) === 0 ? each : checker.getAliasedSymbol(each);
                return target.declarations[0]?.kind === SyntaxKind.SourceFile ? Result.succeed({ name: each.name, target }) : Result.fail({ each, target });
            });
            const [rows, unresolved] = Array.partition(members, ({ each, target }) =>
                Array.matchLeft(declarations(target), {
                    onEmpty: () => Result.fail(each.name),
                    onNonEmpty: (first, rest) => {
                        const file = first.getSourceFile();
                        const held = Array.prepend(
                            rest.filter((node) => node.getSourceFile() === file),
                            first,
                        );
                        const spanned = Array.map(
                            Array.appendAll(
                                held,
                                (each === target ? [] : declarations(each)).filter((node) => node.getSourceFile() === file),
                            ),
                            (node) => (isVariableDeclaration(node) ? node.parent.parent : node),
                        );
                        const [start, end] = [
                            Array.min(
                                Array.map(spanned, (node) => node.getStart(file, true)),
                                Number.Order,
                            ),
                            Array.max(
                                Array.map(spanned, (node) => node.getEnd()),
                                Number.Order,
                            ),
                        ].map((position) => file.getLineAndCharacterOfPosition(position).line + 1);
                        const summary = Option.orElse(firstLine(checker.getDocumentationCommentOfSymbol(each)), () => firstLine(checker.getDocumentationCommentOfSymbol(target)));
                        return Result.succeed([each.name, Array.dedupe(held.map((node) => SyntaxKind[node.kind])).join('+'), `${relative(process.cwd(), file.fileName)}:${start}-${end}`, Option.getOrElse(summary, () => '')].join('\t'));
                    },
                }),
            );
            const held = new Set([...ancestors, handle.path]);
            return [
                {
                    entry,
                    label,
                    key: handle.path,
                    summary: Option.fromUndefinedOr(handle.resolve()).pipe(
                        Option.flatMapNullishOr((node) => node.getSourceFile().statements[0]),
                        Option.filter((first) => isImportDeclaration(first) || isExportDeclaration(first) || (first.jsDoc?.length ?? 0) > 1),
                        Option.flatMapNullishOr((first) => first.jsDoc?.[0]),
                        Option.flatMap((doc) => firstLine(doc.comment.map((part) => part.text).join(''))),
                    ),
                    rows,
                    unresolved,
                },
                ...modules.filter(({ target }) => Option.exists(Array.head(target.declarations), ({ path }) => !held.has(path))).flatMap(({ name, target }) => walk(checker, { entry, label: `${label}.${name}`, module: target, ancestors: held })),
            ];
        },
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

Schema.decodeUnknownEffect(Arguments)(process.argv.slice(2)).pipe(
    Effect.flatMap(
        Effect.fnUntraced(function* ([directory, specifier]) {
            const project = resolve(directory);
            const fs = yield* FileSystem.FileSystem;
            const read = (path: string) => Effect.flatMap(fs.readFileString(path), Schema.decodeEffect(Manifest));
            const { type } = yield* read(join(project, 'package.json'));
            const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: project })));
            const { options } = api.parseCommandLine(OPTIONS);
            const resolver = api.createModuleResolver(options);
            const locate = (each: string) => Option.fromUndefinedOr(resolver.resolveModuleName(each, project, type).resolvedModule);
            const unresolved = (subject: string) => ExportsError.of({ _tag: 'Unresolved' }, `${subject} from ${project}`);
            const { name, version } = yield* Effect.fromOption(Option.flatMapNullishOr(locate(specifier), Struct.get('packageId')), unresolved(specifier));
            const specifiers = yield* name === specifier
                ? Effect.gen(function* () {
                      const manifest = yield* Effect.fromOption(Option.fromUndefinedOr(findPackageJSON(name, pathToFileURL(join(project, 'package.json')))), unresolved(`${name}/package.json`));
                      const { exports } = yield* read(manifest);
                      const [wildcards, literals] = Array.partition(
                          Schema.decodeUnknownOption(Subpaths)(exports).pipe(
                              Option.getOrElse(() => ({ '.': exports })),
                              Record.toEntries,
                          ),
                          ([key, value]) => Option.match(Schema.decodeUnknownOption(Pattern)(key), { onNone: () => Result.fail({ key, value }), onSome: ([head, , tail]) => Result.succeed({ head, tail, value }) }),
                      );
                      const patterns = wildcards.flatMap(({ head, tail, value }) => Array.getSomes(leaves(value).map((leaf) => Schema.decodeUnknownOption(Pattern)(leaf))).map(([from, , to]) => ({ head, tail, from, to })));
                      const globbed = yield* Effect.forEach(patterns, ({ head, tail, from, to }) =>
                          Effect.map(
                              fs.glob(posix.join(from, '**', `*${to}`), { root: dirname(manifest) }),
                              Array.map((match) => {
                                  const star = posix.relative(from, match);
                                  return `${head}${star.slice(0, star.length - to.length)}${tail}`;
                              }),
                          ),
                      );
                      return [...literals.filter(({ value }) => value !== null).map(Struct.get('key')), ...globbed.flat()].map((subpath) => posix.join(name, subpath));
                  })
                : Effect.succeed(Array.empty<string>());
            const located: readonly { readonly entry: string; readonly file: string }[] = Array.filterMap(Array.dedupe([specifier, ...specifiers]), (each) => Option.match(locate(each), { onNone: () => Result.fail(each), onSome: ({ resolvedFileName }) => Result.succeed({ entry: each, file: resolvedFileName }) }));
            const entries = Array.dedupeWith(located, (left, right) => left.file === right.file);
            const files = entries.map(Struct.get('file'));
            const { checker } = api.createProgram(files, options).getProject();
            const groups = Array.dedupeWith(
                Array.zip(entries, checker.getSymbolOfSourceFile(files)).flatMap(([{ entry }, module]) => (module === undefined ? [] : walk(checker, { entry, label: entry, module, ancestors: new Set() }))),
                (left, right) => left.key === right.key,
            ).filter(({ rows }) => Array.isReadonlyArrayNonEmpty(rows));
            const members = Number.sumAll(groups.map(({ rows }) => rows.length));
            const folder = join(tmpdir(), 'exports', `${name}@${version}`);
            if (members === 0) {
                return yield* ExportsError.of({ _tag: 'Empty' }, specifier)();
            }
            yield* Effect.forEach(groups, ({ label, rows }) => Effect.andThen(fs.makeDirectory(dirname(join(folder, label)), { recursive: true }), fs.writeFileString(join(folder, `${label}.tsv`), `${rows.join('\n')}\n`)), { discard: true });
            const [listed, others] = Array.partition(groups, (group) => (group.entry === specifier ? Result.succeed(group) : Result.fail(group)));
            const rest = Record.toEntries(Array.groupBy(others, Struct.get('entry')));
            return [
                `exports: ${name}@${version}`,
                `folder: ${folder}`,
                `members: ${members}`,
                ...Array.match(groups.flatMap(Struct.get('unresolved')), { onEmpty: () => [], onNonEmpty: (names) => [`unresolved: ${names.join(', ')}`] }),
                `groups: ${listed.length}`,
                ...listed.map(({ label, rows, summary }) => `    ${[label, rows.length, Option.getOrElse(summary, () => '')].join('\t')}`),
                ...Array.match(rest, { onEmpty: () => [], onNonEmpty: () => [`entries: ${rest.length}`] }),
                ...rest.map(([entry, held]) => `    ${[entry, held.length, Number.sumAll(held.map(({ rows }) => rows.length))].join('\t')}`),
            ].join('\n');
        }, Effect.scoped),
    ),
    Effect.flatMap(Console.log),
    Effect.provide(layer),
    runMain(),
);
