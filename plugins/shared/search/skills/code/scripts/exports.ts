import { findPackageJSON } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, posix, relative } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { version } from '@typescript/native';
import { InternalSymbolName, isExportDeclaration, isImportDeclaration, isVariableDeclaration, SyntaxKind } from '@typescript/native/ast';
import { API, ModuleKind, type ModuleResolver, type Symbol, SymbolFlags } from '@typescript/native/sync';
import { Array, Chunk, Console, Effect, FileSystem, HashSet, Match, Number, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Argument, CliError, Command } from 'effect/cli';

// --- [VALUES] --------------------------------------------------------------------------

const OPTIONS = { module: ModuleKind.NodeNext, allowJs: true, types: [] };
const FIRST_LINE = /\S.*/v;
const bounds = Struct.makeReducer({ start: Number.ReducerMin, end: Number.ReducerMax });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ type: Schema.optionalKey(Schema.String), exports: Schema.optionalKey(Schema.Json) })));
const userError = (message: string) => () => new CliError.UserError({ cause: message, userMessage: message });
const firstLine = (text: string) => FIRST_LINE.exec(text)?.[0] ?? '';
const targets: (value: unknown) => readonly string[] = Match.type<unknown>().pipe(
    Match.when(Predicate.isString, (value) => [value]),
    Match.when(Predicate.isObjectOrArray, (value) => Object.values(value).flatMap(targets)),
    Match.orElse(() => []),
);

const subpaths = Effect.fnUntraced(function* (root: string, exports: Schema.Json = null) {
    const fs = yield* FileSystem.FileSystem;
    const [patterns, literal] = Array.partition(
        Object.entries(Predicate.isReadonlyObject(exports) ? exports : {}).filter(([key]) => key.startsWith('./')),
        ([key, value]) => (key.includes('*') ? Result.succeed({ key, value }) : Result.fail(key)),
    );
    const matched = yield* Effect.forEach(
        patterns.flatMap(({ key, value }) => [...new Set(targets(value))].filter((target) => target.includes('*')).map((target) => ({ key, target }))),
        ({ key, target }) => {
            const [from = '', to = ''] = target.slice(2).split('*');
            return Effect.map(fs.glob(posix.join(posix.dirname(`${from}*`), '**', `*${to}`), { root }), (files) => files.filter((file) => file.startsWith(from) && file.endsWith(to)).map((file) => key.replace('*', () => file.slice(from.length, file.length - to.length))));
        },
    );
    return [...literal, ...matched.flat()];
});

const inspect = (api: API, files: readonly string[], entries: readonly string[], resolver: ModuleResolver) => {
    using program = api.createProgram(files, OPTIONS, { moduleResolver: resolver });
    const { checker } = program.getProject();
    const cwd = process.cwd();
    const describe = function* (exported: Symbol, target: Symbol) {
        const declared = Array.flatMapNullishOr(target.declarations, (handle) => handle.resolve());
        const file = declared[0]?.getSourceFile();
        const summary = firstLine(yield* exported.getDocumentationComment.gen(checker)) || (target === exported ? '' : firstLine(yield* target.getDocumentationComment.gen(checker)));
        return Result.map(
            Result.fromNullishOr(file, () => exported.name),
            (source) => {
                const local = declared.filter((node) => node.getSourceFile() === source);
                const aliases = target === exported ? [] : Array.flatMapNullishOr(exported.declarations, (handle) => (handle.path === source.path ? handle.resolve() : undefined));
                const { start, end } = bounds.combineAll(
                    Iterator.concat(local, aliases).map((node) => {
                        const statement = isVariableDeclaration(node) ? node.parent.parent : node;
                        return { start: statement.getStart(source, true), end: statement.getEnd() };
                    }),
                );
                const span = [start, end].map((position) => source.getLineAndCharacterOfPosition(position).line + 1).join('-');
                const kinds = Array.dedupe(local.map(({ kind }) => SyntaxKind[kind])).join('+');
                return [exported.name, kinds, `${relative(cwd, source.fileName)}:${span}`, summary].join('\t');
            },
        );
    };
    const group = (entry: string, label: string, symbol: Symbol) => {
        const [members, table] = api.batch(checker.getExportsOfModule.gen(symbol), symbol.getExports.gen());
        const [modules, values] = Array.separate(
            api.batch(
                ...[...members, ...Array.fromNullishOr(table.get(InternalSymbolName.ExportEquals))].map(function* (exported) {
                    const target = (exported.flags & SymbolFlags.Alias) === 0 ? exported : yield* checker.getAliasedSymbol.gen(exported);
                    return target.declarations[0]?.kind === SyntaxKind.SourceFile ? Result.succeed({ entry, label: `${label}.${exported.name}`, symbol: target }) : Result.fail(yield* describe(exported, target));
                }),
            ),
        );
        const [rows, unresolved] = Array.separate(values);
        const first = symbol.declarations[0]?.resolve()?.getSourceFile().statements[0];
        const isOverview = first !== undefined && (isImportDeclaration(first) || isExportDeclaration(first) || (first.jsDoc?.length ?? 0) > 1);
        const summary = isOverview ? firstLine(first.jsDoc?.[0]?.comment.map(({ text }) => text).join('') ?? '') : '';
        return { output: { entry, label, summary, rows, unresolved }, modules };
    };
    const initial = { visited: HashSet.empty<string>(), groups: Chunk.empty<ReturnType<typeof group>['output']>() };
    const visit = (state: typeof initial, { entry, label, symbol }: ReturnType<typeof group>['modules'][number]): typeof initial => {
        const path = symbol.declarations[0]?.path ?? symbol.name;
        return HashSet.has(state.visited, path) ? state : collect(state, path, group(entry, label, symbol));
    };
    const collect = (state: typeof initial, path: string, { output, modules }: ReturnType<typeof group>): typeof initial => modules.reduce(visit, { visited: HashSet.add(state.visited, path), groups: Array.isReadonlyArrayEmpty(output.rows) ? state.groups : Chunk.append(state.groups, output) });
    const roots = Array.zip(entries, checker.getSymbolOfSourceFile(files)).flatMap(([entry, symbol]) => Array.fromNullishOr(symbol).map((module) => ({ entry, label: entry, symbol: module })));
    return Chunk.toArray(roots.reduce(visit, initial).groups);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const command = Command.make(
    'exports',
    { project: Argument.Directory('project', { mustExist: true }).pipe(Argument.withDescription('Folder of the project that installs the package')), specifier: Argument.String('specifier').pipe(Argument.withSchema(Schema.NonEmptyString), Argument.withDescription('Package name, or one subpath of it')) },
    Effect.fnUntraced(function* ({ project, specifier }) {
        const fs = yield* FileSystem.FileSystem;
        const read = (path: string) => Effect.flatMap(fs.readFileString(path), decodeManifest);
        const projectManifest = join(project, 'package.json');
        const { type } = yield* read(projectManifest);
        const mode = type === 'module' ? ModuleKind.ESNext : ModuleKind.CommonJS;
        const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: project })));
        const resolver = yield* Effect.acquireDisposable(Effect.sync(() => api.createModuleResolver(OPTIONS)));
        const requested = resolver.resolveModuleName(specifier, project, mode);
        const packageId = yield* Effect.fromNullishOr(requested.resolvedModule?.packageId).pipe(Effect.mapError(userError(`${specifier} does not resolve from ${project}`)));
        const { name } = packageId;
        const manifest = name === specifier ? findPackageJSON(name, pathToFileURL(projectManifest)) : undefined;
        const listed = manifest === undefined ? [] : yield* Effect.flatMap(read(manifest), ({ exports }) => subpaths(dirname(manifest), exports));
        const names = [...new Set(listed.map((subpath) => posix.join(name, subpath)))].filter((entry) => entry !== specifier);
        const groups = yield* Effect.sync(() => {
            const resolved = api.batch(...names.map((entry) => resolver.resolveModuleName.gen(entry, project, mode)));
            const files = Array.groupBy(
                Array.zip([specifier, ...names], [requested, ...resolved]).flatMap(([entry, { resolvedModule }]) => Array.fromNullishOr(resolvedModule).map(({ resolvedFileName }) => ({ entry, resolvedFileName }))),
                Struct.get('resolvedFileName'),
            );
            return inspect(
                api,
                Record.keys(files),
                Record.values(files).map(([first]) => first.entry),
                resolver,
            );
        }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, userError(`${specifier} exports nothing`)));
        const id = `${name}@${packageId.version}`;
        const folder = join(tmpdir(), 'exports', id);
        yield* Effect.forEach(
            groups,
            ({ label, rows }) => {
                const path = join(folder, `${label}.tsv`);
                return Effect.andThen(fs.makeDirectory(dirname(path), { recursive: true }), fs.writeFileString(path, `${rows.join('\n')}\n`));
            },
            { discard: true },
        );
        const count = (counted: readonly (typeof groups)[number][]) => Number.sumAll(counted.values().map(({ rows }) => rows.length));
        const { [specifier]: requestedGroups = [], ...others } = Array.groupBy(groups, Struct.get('entry'));
        const unresolved = groups.flatMap(Struct.get('unresolved'));
        const entries = Record.toEntries(others);
        yield* Console.log(
            [
                `exports: ${id}`,
                `folder: ${folder}`,
                `members: ${count(groups)}`,
                ...(Array.isReadonlyArrayEmpty(unresolved) ? [] : [`unresolved: ${unresolved.join(', ')}`]),
                `groups: ${requestedGroups.length}`,
                ...requestedGroups.map(({ label, rows, summary }) => `    ${[label, rows.length, summary].join('\t')}`),
                ...(Array.isReadonlyArrayEmpty(entries) ? [] : [`entries: ${entries.length}`]),
                ...entries.map(([entry, entryGroups]) => `    ${[entry, entryGroups.length, count(entryGroups)].join('\t')}`),
            ].join('\n'),
        );
    }, Effect.scoped),
).pipe(Command.withDescription('Lists every export of an installed package, as TSV files of name, kind, span, and summary'));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(Command.run(command, { version }).pipe(Effect.provide(layer)));
