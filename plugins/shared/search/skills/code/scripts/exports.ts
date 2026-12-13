import { findPackageJSON } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, posix, relative, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { isExportDeclaration, isImportDeclaration, isVariableDeclaration, SyntaxKind } from '@typescript/native/ast';
import { API, type Checker, ModuleKind, type Symbol, SymbolFlags } from '@typescript/native/sync';
import { Array, Console, Effect, FileSystem, Filter, Function, Match, Number, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Arguments = Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString]);
const decodePattern = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([Schema.String, '*', Schema.String]));
const Subpaths = Schema.Record(Schema.TemplateLiteral(['.', Schema.String]), Schema.Unknown);
const Manifest = Schema.fromJsonString(
    Schema.Struct({
        type: Schema.Union([Schema.Literal('module').transform(ModuleKind.ESNext), Schema.Literal('commonjs').transform(ModuleKind.CommonJS)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed('commonjs'))),
        exports: Schema.optionalKey(Schema.Unknown),
    }),
);
const decodeManifest = Schema.decodeEffect(Manifest);
const decodeSubpaths = Schema.decodeUnknownOption(Subpaths);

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
const declarations = (symbol: Symbol) => Array.filterMap(symbol.declarations, (handle) => Result.fromNullishOr(handle.resolve(), Function.constVoid));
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
                        const inFile = (node: typeof first) => node.getSourceFile() === file;
                        const held = [first, ...rest.filter(inFile)];
                        const [start, end] = [...held, ...(each === target ? [] : declarations(each).filter(inFile))]
                            .reduce<readonly [number, number]>(
                                ([left, right], declaration) => {
                                    const node = isVariableDeclaration(declaration) ? declaration.parent.parent : declaration;
                                    return [Math.min(left, node.getStart(file, true)), Math.max(right, node.getEnd())];
                                },
                                [Infinity, -Infinity],
                            )
                            .map((position) => file.getLineAndCharacterOfPosition(position).line + 1);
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
            const read = (path: string) => Effect.flatMap(fs.readFileString(path), decodeManifest);
            const projectManifest = join(project, 'package.json');
            const { type } = yield* read(projectManifest);
            const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: project })));
            const { options } = api.parseCommandLine(['--module', 'nodenext', '--skipLibCheck', '--types', '']);
            const resolver = yield* Effect.acquireDisposable(Effect.sync(() => api.createModuleResolver(options)));
            const locate = (each: string) => resolver.resolveModuleName(each, project, type).resolvedModule;
            const unresolved = (subject: string) => ExportsError.of({ _tag: 'Unresolved' }, `${subject} from ${project}`);
            const root = yield* Effect.fromOption(Option.fromUndefinedOr(locate(specifier)), unresolved(specifier));
            const { name, version } = yield* Effect.fromOption(Option.fromUndefinedOr(root.packageId), unresolved(specifier));
            const specifiers = yield* name === specifier
                ? Effect.gen(function* () {
                      const manifest = yield* Effect.fromOption(Option.fromUndefinedOr(findPackageJSON(name, pathToFileURL(projectManifest))), unresolved(`${name}/package.json`));
                      const { exports } = yield* read(manifest);
                      const [wildcards, literals] = Array.partition(
                          decodeSubpaths(exports).pipe(
                              Option.getOrElse(() => ({ '.': exports })),
                              Record.toEntries,
                          ),
                          ([key, value]) => Option.match(decodePattern(key), { onNone: () => Result.fail({ key, value }), onSome: ([head, , tail]) => Result.succeed({ head, tail, value }) }),
                      );
                      const patterns = wildcards.flatMap(({ head, tail, value }) =>
                          Array.filterMap(
                              leaves(value),
                              Filter.fromPredicateOption((leaf) => Option.map(decodePattern(leaf), ([from, , to]) => ({ head, tail, from: from.replace(/^\.\//u, ''), to }))),
                          ),
                      );
                      const globbed = yield* Effect.forEach(patterns, ({ head, tail, from, to }) =>
                          Effect.map(fs.glob(posix.join(posix.dirname(`${from}*`), '**', `*${to}`), { root: dirname(manifest) }), (matches) => matches.filter((match) => match.startsWith(from) && match.endsWith(to)).map((match) => `${head}${match.slice(from.length, match.length - to.length)}${tail}`)),
                      );
                      return [...literals.filter(({ value }) => value !== null).map(Struct.get('key')), ...globbed.flat()].map((subpath) => posix.join(name, subpath));
                  })
                : Effect.succeed(Array.empty<string>());
            const located = Array.filterMap(Array.dedupe(specifiers), (entry) => (entry === specifier ? Result.failVoid : Result.fromNullishOr(locate(entry), Function.constVoid).pipe(Result.map(({ resolvedFileName }) => ({ entry, resolvedFileName })))));
            const entries = Array.dedupeWith([{ entry: specifier, resolvedFileName: root.resolvedFileName }, ...located], (left, right) => left.resolvedFileName === right.resolvedFileName);
            const files = entries.map(Struct.get('resolvedFileName'));
            const { checker } = api.createProgram(files, options).getProject();
            const groups = yield* Effect.fromOption(
                Option.liftPredicate(
                    Array.dedupeWith(
                        Array.zip(entries, checker.getSymbolOfSourceFile(files)).flatMap(([{ entry }, module]) => (module === undefined ? [] : walk(checker, { entry, label: entry, module, ancestors: new Set() }))),
                        (left, right) => left.key === right.key,
                    ).filter(({ rows }) => Array.isReadonlyArrayNonEmpty(rows)),
                    Array.isReadonlyArrayNonEmpty,
                ),
                ExportsError.of({ _tag: 'Empty' }, specifier),
            );
            const members = Number.sumAll(groups.map(({ rows }) => rows.length));
            const folder = join(tmpdir(), 'exports', `${name}@${version}`);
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
