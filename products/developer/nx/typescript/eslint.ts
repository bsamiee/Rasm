import { createRequire } from 'node:module';
import { join, posix, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { normalizePath, type PackageManager, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getFilesInDirectoryUsingContext, isRelativePath } from '@nx/devkit/internal';
import { above, caching, EXEC, required } from '@rasm/nx/inference';
import { Array, Cause, Effect, Filter, Function, Option, Record, Result, Schema, Stream, Struct } from 'effect';
import type { ESLint } from 'eslint';
import { connected } from '#/programs';
import { MANIFEST } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ESLINT = ['eslint.config.js', 'eslint.config.mjs', 'eslint.config.cjs', 'eslint.config.ts', 'eslint.config.mts', 'eslint.config.cts'];

// --- [MODELS] --------------------------------------------------------------------------

const Literal = Schema.Struct({ text: Schema.String }).annotate({ description: 'A module specifier literal of a source file the native TypeScript API parses' });
const Calculated = Schema.Struct({
    languageOptions: Schema.Struct({ parserOptions: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    settings: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
}).annotate({
    description: 'The parser options and shared settings of the configuration ESLint calculates for one file: a project or projectService parser option builds a TypeScript program over the tsconfig chain and upstream sources, and shared settings carry the resolvers rules read other files through',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const imported = Effect.fnUntraced(function* (workspaceRoot: string, compiler: string, configs: Array.NonEmptyReadonlyArray<string>) {
    const api = yield* connected(workspaceRoot, compiler, Array.headNonEmpty(configs));
    const specified = (file: string) =>
        Effect.map(Effect.acquireDisposable(Effect.try({ try: () => api.createSourceFileFromFile(file), catch: (cause) => new Cause.UnknownError(cause, `${compiler}/sync parses no ${file}`) })), ({ sourceFile }) =>
            Array.filterMap(sourceFile.imports, Filter.fromPredicateOption(Schema.decodeUnknownOption(Literal))).map(({ text }) => [text, join(workspaceRoot, file)] as const),
        );
    const reached = Effect.fnUntraced(function* ({ pending, seen }: { readonly pending: readonly string[]; readonly seen: ReadonlySet<string> }) {
        const found = yield* Effect.forEach(pending, specified);
        const next = [...new Set(Array.filterMap(found.flat(), ([text, from]) => (isRelativePath(text) ? Result.succeed(posix.join(posix.dirname(normalizePath(relative(workspaceRoot, from))), text)) : Result.failVoid)))].filter((at) => !seen.has(at));
        return [Array.zip(pending, found), Option.liftPredicate({ pending: next, seen: new Set([...seen, ...next]) }, () => next.length > 0)] as const;
    });
    return yield* Effect.forEach(
        configs,
        Effect.fnUntraced(function* (config) {
            const visited = yield* Stream.paginate({ pending: [config], seen: new Set([config]) }, reached).pipe(Stream.runCollect);
            const files = visited.map(([file]) => file);
            const { packages, linked, folders, installed } = yield* required([['eslint', join(workspaceRoot, config)], ...visited.flatMap(([, imports]) => imports)]);
            return [config, { config, files, packages: Array.dedupe(['eslint', ...packages]), linked, installed, read: [...files, ...folders.map((folder) => posix.join(normalizePath(relative(workspaceRoot, folder)), '**/*'))] }] as const;
        }),
    );
}, Effect.scoped);

const inspected = Effect.fnUntraced(function* (workspaceRoot: string, compiler: string, manager: PackageManager, rows: Array.NonEmptyReadonlyArray<{ readonly root: string; readonly scope: string; readonly owned: readonly string[] }>) {
    const unanswered = (cause: unknown) => new Cause.UnknownError(cause, `eslint resolved from ${workspaceRoot} answers no config or ignore question`);
    const { ESLint: Linter } = yield* Effect.tryPromise({ try: (): Promise<{ readonly ESLint: typeof ESLint }> => import(pathToFileURL(createRequire(join(workspaceRoot, MANIFEST)).resolve('eslint')).href), catch: unanswered });
    const eslint = new Linter({ cwd: workspaceRoot });
    const linting = (file: string) => Effect.map(Effect.tryPromise({ try: () => eslint.isPathIgnored(join(workspaceRoot, file)), catch: unanswered }), (ignored) => !ignored);
    const reading = (file: string) =>
        Effect.tryPromise({ try: (): Promise<unknown> => eslint.calculateConfigForFile(join(workspaceRoot, file)), catch: unanswered }).pipe(
            Effect.flatMap(Schema.decodeUnknownEffect(Calculated)),
            Effect.map(({ languageOptions, settings }) => [languageOptions.parserOptions['project'], languageOptions.parserOptions['projectService']].some(Boolean) || !Record.isEmptyRecord(settings)),
        );
    const governed = yield* Effect.forEach(
        rows,
        Effect.fnUntraced(function* ({ root, scope, owned }) {
            const config = Option.map(Option.fromUndefinedOr(yield* Effect.tryPromise({ try: () => eslint.findConfigFile(join(workspaceRoot, root, MANIFEST)), catch: unanswered })), (at) => normalizePath(relative(workspaceRoot, at)));
            const linted = yield* Effect.filter(Option.isSome(config) ? owned : [], linting, { concurrency: 'unbounded' });
            return { root, scope, config, lintable: Array.isReadonlyArrayNonEmpty(linted), typed: Option.isSome(yield* Effect.findFirst(linted, reading)) };
        }),
        { concurrency: 'unbounded' },
    );
    const imports = new Map(
        yield* Array.match(Array.dedupe(Array.getSomes(governed.map(({ config }) => config))), {
            onEmpty: () => Effect.succeed([]),
            onNonEmpty: (configs) => imported(workspaceRoot, compiler, configs),
        }),
    );
    return new Map(
        governed.map(({ root, scope, config, lintable, typed }) => {
            const held = Option.flatMapNullishOr(config, (at) => imports.get(at));
            const target = Option.map(lintable ? held : Option.none(), ({ config: at, files, packages, linked }): TargetConfiguration => ({
                command: root === scope ? 'eslint .' : `eslint ./${scope}`,
                options: { cwd: root },
                cache: true,
                inputs: ['default', ...(typed ? ['^default'] : []), ...Array.cartesianWith(['{workspaceRoot}'], files, posix.join), ...Array.match(linked, { onEmpty: () => [], onNonEmpty: (projects) => [{ input: 'default', projects: [...projects] }] }), { externalDependencies: [...packages] }],
                outputs: [],
                metadata: { description: `Lints the files ${at} governs in the project with eslint`, help: { command: `${EXEC[manager]} eslint --help`, example: { args: ['--max-warnings', '0'] } } },
            }));
            const read = Array.fromOption(held).flatMap(Struct.get('read'));
            return [root, Result.succeed({ root, sources: [...Array.cartesianWith(above(root), ESLINT, posix.join), ...read], installed: Array.fromOption(held).flatMap(Struct.get('installed')), targets: Option.toArray(target), typed })] as const;
        }),
    );
});

const linted = Effect.fnUntraced(function* (workspaceRoot: string, compiler: string, manager: PackageManager, roots: readonly { readonly root: string; readonly scope: string }[], options: unknown) {
    const owners = new Map(roots.map(({ root }) => [root, root] as const));
    const scopes = new Map(roots.map(({ root, scope }) => [root, scope] as const));
    const owned = (root: string) =>
        Effect.map(
            Effect.promise(() => getFilesInDirectoryUsingContext(workspaceRoot, scopes.get(root) ?? root)),
            (beneath) => beneath.filter((file) => (findProjectForPath(file, owners) ?? '.') === root),
        );
    const pass = yield* caching<{ readonly root: string; readonly sources: readonly string[]; readonly installed: readonly string[]; readonly targets: readonly TargetConfiguration[]; readonly typed: boolean }>({ name: 'typescript-eslint.hash', modules: [import.meta.url], options, extra: ({ root }) => owned(root) });
    const row = (root: string) => Effect.map(owned(root), (files) => ({ root, scope: scopes.get(root) ?? root, owned: files }));
    const found = yield* pass.recallAll(roots.map(Struct.get('root')), (missed) => Effect.flatMap(Effect.forEach(missed, row, { concurrency: 'unbounded' }), (rows) => inspected(workspaceRoot, compiler, manager, rows)));
    return new Map(Array.filterMap(Array.getSuccesses([...found.values()]), ({ root, targets, typed }) => Result.map(Result.fromOption(Array.head(targets), Function.constVoid), (target) => [root, { target, typed }] as const)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { linted };
