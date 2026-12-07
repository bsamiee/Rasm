import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { createRequire, findPackageJSON, isBuiltin, registerHooks, type ResolveFnOutput, type ResolveHookContext } from 'node:module';
import { extname, relative } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import * as NxWorker from '@rasm/nx/worker';
import { isCallExpression, isExportDeclaration, isExternalModuleReference, isIdentifier, isImportDeclaration, isImportEqualsDeclaration, isNamedExports, isNamedImports, isStringLiteral, type Node, SyntaxKind } from '@typescript/native/ast';
import { API } from '@typescript/native/sync';
import { Array, Cause, Effect, Match, Option, type Record, Result, Schema, String, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface WorkspacePackageRef {
    readonly root: string;
    readonly entry?: string | undefined;
}

interface Task {
    readonly entry: string;
    readonly workspaceRoot: string;
    readonly projectRoot: string;
    readonly sdksRoot?: string;
    readonly workspacePackages?: Record.ReadonlyRecord<string, WorkspacePackageRef>;
}

interface ClosureState {
    readonly seen: ReadonlySet<string>;
    readonly loaded: readonly string[];
    readonly packages: ReadonlySet<string>;
    readonly needsSelfBuild: boolean;
    readonly needsDepBuild: boolean;
}

type ResolveNext = (specifier: string, context?: Partial<ResolveHookContext>) => ResolveFnOutput;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CODE_EXTENSIONS = new Set(['.ts', '.mts', '.cts', '.js', '.mjs', '.cjs']);
const PROBE_SPECIFIER = '__nx_pulumi_esm_resolve_probe__';

// --- [MODELS] --------------------------------------------------------------------------

const PackageName = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));

// --- [SERVICES] ------------------------------------------------------------------------

const resolveHook: { next: ResolveNext | null } = { next: null };

const captureResolveHook = (nextResolve: ResolveNext) => {
    resolveHook.next = nextResolve;
    return { url: 'data:text/javascript,', shortCircuit: true };
};

registerHooks({
    resolve: (specifier, context, nextResolve) => (specifier === PROBE_SPECIFIER ? captureResolveHook(nextResolve) : nextResolve(specifier, context)),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const safeRealpath = UndefinedOr.liftThrowable((at: string) => realpathSync(at));
const safeFindPackageJson = UndefinedOr.liftThrowable(findPackageJSON);
const safeFileUrlToPath = UndefinedOr.liftThrowable(fileURLToPath);
const isInsideFolder = (folder: string, target: string) => NxWorker.evaluate.isContained(relative(folder, target));
const addPackage = (state: ClosureState, pkgName: string): ClosureState => ({
    ...state,
    packages: new Set([...state.packages, pkgName]),
});

const extractNodeSpecifier = (node: Node): Option.Option<string> =>
    Match.value(node).pipe(
        Match.when(isImportDeclaration, (decl) => {
            const clause = decl.importClause;
            const isTypeOnly = clause?.phaseModifier === SyntaxKind.TypeKeyword || (clause?.name === undefined && clause?.namedBindings !== undefined && isNamedImports(clause.namedBindings) && clause.namedBindings.elements.length > 0 && clause.namedBindings.elements.every((element) => element.isTypeOnly));
            return !isTypeOnly && isStringLiteral(decl.moduleSpecifier) && String.isNonEmpty(decl.moduleSpecifier.text) ? Option.some(decl.moduleSpecifier.text) : Option.none();
        }),
        Match.when(isExportDeclaration, (decl) => {
            const isTypeOnly = decl.isTypeOnly || (decl.exportClause !== undefined && isNamedExports(decl.exportClause) && decl.exportClause.elements.length > 0 && decl.exportClause.elements.every((element) => element.isTypeOnly));
            return !isTypeOnly && decl.moduleSpecifier !== undefined && isStringLiteral(decl.moduleSpecifier) && String.isNonEmpty(decl.moduleSpecifier.text) ? Option.some(decl.moduleSpecifier.text) : Option.none();
        }),
        Match.when(isImportEqualsDeclaration, (decl) => (!decl.isTypeOnly && isExternalModuleReference(decl.moduleReference) && isStringLiteral(decl.moduleReference.expression) && String.isNonEmpty(decl.moduleReference.expression.text) ? Option.some(decl.moduleReference.expression.text) : Option.none())),
        Match.when(isCallExpression, (call) => {
            const [first] = call.arguments;
            const isDynamicImport = call.expression.kind === SyntaxKind.ImportKeyword && first !== undefined;
            const isRequire = isIdentifier(call.expression) && call.expression.text === 'require' && call.arguments.length === 1 && first !== undefined;
            return (isDynamicImport || isRequire) && isStringLiteral(first) && String.isNonEmpty(first.text) ? Option.some(first.text) : Option.none();
        }),
        Match.orElse(Option.none<string>),
    );

const collectSpecifiers = (node: Node): readonly string[] => [...Array.fromOption(extractNodeSpecifier(node)), ...[...node.childrenIter()].flatMap(collectSpecifiers)];

const packageNameFromSpecifier = (specifier: string): string => {
    const parts = specifier.split('/');
    return specifier.startsWith('@') ? parts.slice(0, 2).join('/') : (parts[0] ?? specifier);
};

const readPackageName = (manifestPath: string): Option.Option<string> =>
    Result.try(() => readFileSync(manifestPath, 'utf-8')).pipe(
        Result.flatMap((text) => Schema.decodeResult(PackageName)(text)),
        Option.getSuccess,
        Option.map(({ name }) => name),
    );

const ensureEsmResolve = Effect.fnUntraced(function* () {
    return yield* Option.fromNullishOr(resolveHook.next).pipe(
        Option.match({
            onSome: Effect.succeed,
            onNone: () =>
                Effect.tryPromise({
                    try: () => import(PROBE_SPECIFIER),
                    catch: (cause) => new Cause.UnknownError(cause, 'Failed to initialize Node ESM resolve hook'),
                }).pipe(Effect.map(() => resolveHook.next)),
        }),
    );
});

const inspectExisting = Effect.fnUntraced(function* ({ entry, workspaceRoot, projectRoot, sdksRoot, workspacePackages = {} }: Task) {
    const esmResolve = yield* ensureEsmResolve();
    const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: workspaceRoot })));
    const realWorkspaceRoot = safeRealpath(workspaceRoot) ?? workspaceRoot;
    const realProjectRoot = safeRealpath(projectRoot) ?? projectRoot;
    const realSdksRoot = sdksRoot === undefined ? undefined : (safeRealpath(sdksRoot) ?? sdksRoot);
    const entryReal = safeRealpath(entry) ?? entry;

    const extractSpecifiers = (filePath: string, source: string): readonly string[] => {
        using retained = api.createSourceFile(filePath, source);
        return Array.dedupe(collectSpecifiers(retained.sourceFile));
    };

    const markMissing = (state: ClosureState, at: string): ClosureState =>
        Match.value({
            isSdk: realSdksRoot !== undefined && isInsideFolder(realSdksRoot, at),
            isSelf: isInsideFolder(realProjectRoot, at),
        }).pipe(
            Match.when({ isSdk: true }, () => state),
            Match.when({ isSelf: true }, () => ({ ...state, needsSelfBuild: true })),
            Match.orElse(() => ({ ...state, needsDepBuild: true })),
        );

    const resolveSpecifier = (specifier: string, parentFile: string, parentURL: string): Option.Option<string> =>
        Option.fromNullishOr(esmResolve).pipe(
            Option.flatMap((resolve) => Option.getSuccess(Result.try(() => resolve(specifier, { parentURL, conditions: ['node', 'import'] })))),
            Option.match({
                onSome: ({ url }) => Option.fromUndefinedOr(url.startsWith('file:') ? safeFileUrlToPath(url) : undefined),
                onNone: () => Option.getSuccess(Result.try(() => createRequire(parentFile).resolve(specifier))),
            }),
        );

    const recordResolved = (acc: readonly [ClosureState, readonly string[]], filePath: string, specifier: string, parentFile: string): readonly [ClosureState, readonly string[]] => {
        const [state, discovered] = acc;
        const resolvedReal = safeRealpath(filePath) ?? filePath;
        const isExternal = !isInsideFolder(realWorkspaceRoot, resolvedReal) || resolvedReal.split(/[/\\]/u).includes('node_modules');
        const isSdk = realSdksRoot !== undefined && isInsideFolder(realSdksRoot, resolvedReal);
        return Match.value({ isExternal, isSdk, exists: existsSync(resolvedReal), seen: state.seen.has(resolvedReal) }).pipe(
            Match.when({ isExternal: true }, () => {
                const manifest = safeFindPackageJson(specifier, parentFile);
                const pkgName = Option.getOrElse(manifest === undefined ? Option.none() : readPackageName(manifest), () => packageNameFromSpecifier(specifier));
                return [addPackage(state, pkgName), discovered] as const;
            }),
            Match.when({ isSdk: true }, () => acc),
            Match.when({ exists: false }, () => [markMissing(state, resolvedReal), discovered] as const),
            Match.when({ seen: true }, () => acc),
            Match.orElse(() => [{ ...state, seen: new Set([...state.seen, resolvedReal]), loaded: [...state.loaded, resolvedReal] }, CODE_EXTENSIONS.has(extname(resolvedReal)) ? [...discovered, resolvedReal] : discovered] as const),
        );
    };

    const recordUnresolved = (acc: readonly [ClosureState, readonly string[]], specifier: string, parentFile: string): readonly [ClosureState, readonly string[]] => {
        const [state, discovered] = acc;
        const isSdk = realSdksRoot !== undefined && isInsideFolder(realSdksRoot, parentFile);
        const isRelative = specifier.startsWith('.') || specifier.startsWith('#');
        const pkgName = packageNameFromSpecifier(specifier);
        return Match.value({ isSdk, isRelative }).pipe(
            Match.when({ isSdk: true }, () => acc),
            Match.when({ isRelative: true }, () => [markMissing(state, parentFile), discovered] as const),
            Match.orElse(() =>
                Option.match(Option.fromUndefinedOr(workspacePackages[pkgName]), {
                    onNone: () => [addPackage(state, pkgName), discovered] as const,
                    onSome: (pkg) => (specifier === pkgName && pkg.entry !== undefined && existsSync(pkg.entry) ? recordResolved(acc, pkg.entry, specifier, parentFile) : ([{ ...state, needsDepBuild: true }, discovered] as const)),
                }),
            ),
        );
    };

    const stepFile = (acc: readonly [ClosureState, readonly string[]], current: string): readonly [ClosureState, readonly string[]] => {
        const source = CODE_EXTENSIONS.has(extname(current)) ? Result.try(() => readFileSync(current, 'utf-8')) : Result.failVoid;
        return Result.match(source, {
            onFailure: () => acc,
            onSuccess: (text) => {
                const parentURL = pathToFileURL(current).href;
                return extractSpecifiers(current, text)
                    .filter((item) => !isBuiltin(item))
                    .reduce(
                        (running, specifier) =>
                            Option.match(resolveSpecifier(specifier, current, parentURL), {
                                onSome: (filePath) => recordResolved(running, filePath, specifier, current),
                                onNone: () => recordUnresolved(running, specifier, current),
                            }),
                        acc,
                    );
            },
        });
    };

    const walk = (frontier: readonly string[], state: ClosureState): ClosureState =>
        Array.match(frontier, {
            onEmpty: () => state,
            onNonEmpty: (files) => {
                const [nextState, discovered] = files.reduce<readonly [ClosureState, readonly string[]]>(stepFile, [state, Array.empty<string>()]);
                return walk(discovered, nextState);
            },
        });

    const final = walk([entryReal], {
        seen: new Set([entryReal]),
        loaded: [entryReal],
        packages: new Set(),
        needsSelfBuild: false,
        needsDepBuild: false,
    });

    return {
        exists: true,
        needsSelfBuild: final.needsSelfBuild,
        needsDepBuild: final.needsDepBuild,
        packages: Array.fromIterable(final.packages).toSorted(),
        loaded: Array.dedupe(final.loaded),
    };
}, Effect.scoped);

const evaluate = (task: Task) => (existsSync(task.entry) ? inspectExisting(task) : Effect.succeed({ exists: false, needsSelfBuild: true, needsDepBuild: false, packages: Array.empty<string>(), loaded: Array.empty<string>() }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
