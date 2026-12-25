import { findPackageJSON } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, posix, relative } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { version as compiler } from '@typescript/native';
import { isExportDeclaration, isImportDeclaration, isVariableDeclaration, SyntaxKind } from '@typescript/native/ast';
import { API, type Checker, ModuleKind, type Symbol, SymbolFlags } from '@typescript/native/sync';
import { Array, Console, Effect, FileSystem, Match, Number, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Argument, CliError, Command } from 'effect/cli';

// --- [TYPES] ---------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(Schema.Struct({ type: Schema.optionalKey(Schema.String), exports: Schema.optionalKey(Schema.Json) }));

type Module = { readonly entry: string; readonly label: string; readonly symbol: Symbol };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.decodeEffect(Manifest);
const userError = (message: string) => () => new CliError.UserError({ cause: message, userMessage: message });
const firstLine = (text: string) => /\S.*/v.exec(text)?.[0] ?? '';
const targets: (value: unknown) => readonly string[] = Match.type<unknown>().pipe(
    Match.when(Predicate.isString, (value) => [value]),
    Match.when(Predicate.isObjectOrArray, (value) => Object.values(value).flatMap(targets)),
    Match.orElse(() => []),
);
const nodes = ({ declarations }: Symbol) => declarations.flatMap((handle) => Array.fromNullishOr(handle.resolve()));

const subpaths = Effect.fnUntraced(function* (root: string, exports: Schema.Json) {
    const fs = yield* FileSystem.FileSystem;
    const [patterns, literal] = Array.partition(
        Object.entries(Predicate.isReadonlyObject(exports) ? exports : {}).filter(([key]) => key.startsWith('./')),
        ([key, value]) => (key.includes('*') ? Result.succeed({ key, value }) : Result.fail(key)),
    );
    const matched = yield* Effect.forEach(
        patterns.flatMap(({ key, value }) => targets(value).flatMap((target) => (target.includes('*') ? [[key.split('*'), target.slice(2).split('*')] as const] : []))),
        ([[head = '', tail = ''], [from = '', to = '']]) => Effect.map(fs.glob(posix.join(posix.dirname(`${from}*`), '**', `*${to}`), { root }), (files) => files.filter((file) => file.startsWith(from) && file.endsWith(to)).map((file) => `${head}${file.slice(from.length, file.length - to.length)}${tail}`)),
    );
    return [...literal, ...matched.flat()];
});

const describe = (checker: Checker, exported: Symbol, target: Symbol) => {
    const declared = nodes(target);
    return Result.map(
        Result.fromNullishOr(declared[0]?.getSourceFile(), () => exported.name),
        (file) => {
            const isLocal = (node: (typeof declared)[number]) => node.getSourceFile() === file;
            const local = declared.filter(isLocal);
            const statements = [...local, ...nodes(exported).filter(isLocal)].map((node) => (isVariableDeclaration(node) ? node.parent.parent : node));
            const [start, end] = statements.reduce<readonly [number, number]>(([left, right], node) => [Math.min(left, node.getStart(file, true)), Math.max(right, node.getEnd())], [Infinity, -Infinity]);
            const span = [start, end].map((position) => file.getLineAndCharacterOfPosition(position).line + 1).join('-');
            const kinds = Array.dedupe(local.map(({ kind }) => SyntaxKind[kind])).join('+');
            return [exported.name, kinds, `${relative(process.cwd(), file.fileName)}:${span}`, firstLine(exported.getDocumentationComment(checker)) || firstLine(target.getDocumentationComment(checker))].join('\t');
        },
    );
};

const inspect = (checker: Checker, { entry, label, symbol }: Module) => {
    const assigned = symbol
        .getExports()
        .values()
        .filter(({ name }) => name === 'export=');
    const members = [...checker.getExportsOfModule(symbol), ...assigned].map((exported) => ({ exported, target: (exported.flags & SymbolFlags.Alias) === 0 ? exported : checker.getAliasedSymbol(exported) }));
    const [modules, values] = Array.partition(members, ({ exported, target }) => (target.declarations[0]?.kind === SyntaxKind.SourceFile ? Result.succeed<Module>({ entry, label: `${label}.${exported.name}`, symbol: target }) : Result.fail({ exported, target })));
    const [rows, unresolved] = Array.partition(values, ({ exported, target }) => describe(checker, exported, target));
    const first = nodes(symbol)[0]?.getSourceFile().statements[0];
    const isOverview = first !== undefined && (isImportDeclaration(first) || isExportDeclaration(first) || (first.jsDoc?.length ?? 0) > 1);
    const summary = isOverview ? firstLine(first.jsDoc?.[0]?.comment.map(({ text }) => text).join('') ?? '') : '';
    return { group: { entry, label, path: symbol.declarations[0]?.path, summary, rows, unresolved }, modules };
};
type Group = ReturnType<typeof inspect>['group'];

const collect =
    (checker: Checker) =>
    (groups: readonly Group[], module: Module): readonly Group[] => {
        const { group, modules } = groups.some(({ path }) => path === module.symbol.declarations[0]?.path) ? { group: [], modules: [] } : inspect(checker, module);
        return modules.reduce(collect(checker), groups.concat(group));
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

const command = Command.make(
    'exports',
    { project: Argument.Directory('project', { mustExist: true }).pipe(Argument.withDescription('Folder of the project that installs the package')), specifier: Argument.String('specifier').pipe(Argument.withSchema(Schema.NonEmptyString), Argument.withDescription('Package name, or one subpath of it')) },
    Effect.fnUntraced(function* ({ project, specifier }) {
        const fs = yield* FileSystem.FileSystem;
        const read = (path: string) => Effect.flatMap(fs.readFileString(path), decodeManifest);
        const { type } = yield* read(join(project, 'package.json'));
        const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: project })));
        const { options } = api.parseCommandLine(['--module', 'nodenext', '--allowJs', '--skipLibCheck', '--types', '']);
        const resolver = yield* Effect.acquireDisposable(Effect.sync(() => api.createModuleResolver(options)));
        const locate = (entry: string) => resolver.resolveModuleName(entry, project, type === 'module' ? ModuleKind.ESNext : ModuleKind.CommonJS).resolvedModule;
        const { name, version } = yield* Effect.fromNullishOr(locate(specifier)?.packageId).pipe(Effect.mapError(userError(`${specifier} does not resolve from ${project}`)));
        const manifest = findPackageJSON(name, pathToFileURL(join(project, 'package.json')));
        const listed = name === specifier && manifest !== undefined ? yield* Effect.flatMap(read(manifest), ({ exports = null }) => subpaths(dirname(manifest), exports)) : [];
        const entries = Array.dedupeWith(
            [specifier, ...listed.map((subpath) => posix.join(name, subpath))].flatMap((entry) => Array.fromNullishOr(locate(entry)).map(({ resolvedFileName }) => ({ entry, file: resolvedFileName }))),
            (left, right) => left.file === right.file,
        );
        const groups = yield* Effect.sync(() => {
            using program = api.createProgram(entries.map(Struct.get('file')), options);
            const { checker } = program.getProject();
            const modules = checker.getSymbolOfSourceFile(entries.map(Struct.get('file')));
            return entries
                .flatMap(({ entry }, index) => Array.fromNullishOr(modules[index]).map((symbol) => ({ entry, label: entry, symbol })))
                .reduce(collect(checker), Array.empty<Group>())
                .filter(({ rows }) => Array.isReadonlyArrayNonEmpty(rows));
        }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, userError(`${specifier} exports nothing`)));
        const folder = join(tmpdir(), 'exports', `${name}@${version}`);
        yield* Effect.forEach(groups, ({ label, rows }) => Effect.andThen(fs.makeDirectory(dirname(join(folder, label)), { recursive: true }), fs.writeFileString(join(folder, `${label}.tsv`), `${rows.join('\n')}\n`)), { discard: true });
        const count = (counted: readonly Group[]) => Number.sumAll(counted.map(({ rows }) => rows.length));
        const { [specifier]: requestedGroups = [], ...others } = Array.groupBy(groups, Struct.get('entry'));
        const unresolved = groups.flatMap(Struct.get('unresolved'));
        yield* Console.log(
            [
                `exports: ${name}@${version}`,
                `folder: ${folder}`,
                `members: ${count(groups)}`,
                ...(Array.isReadonlyArrayEmpty(unresolved) ? [] : [`unresolved: ${unresolved.join(', ')}`]),
                `groups: ${requestedGroups.length}`,
                ...requestedGroups.map(({ label, rows, summary }) => `    ${[label, rows.length, summary].join('\t')}`),
                ...(Record.isEmptyReadonlyRecord(others) ? [] : [`entries: ${Record.size(others)}`]),
                ...Record.toEntries(others).map(([entry, entryGroups]) => `    ${[entry, entryGroups.length, count(entryGroups)].join('\t')}`),
            ].join('\n'),
        );
    }, Effect.scoped),
).pipe(Command.withDescription('Lists every export of an installed package, as TSV files of name, kind, span, and summary'));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(Command.run(command, { version: compiler }).pipe(Effect.provide(layer)));
