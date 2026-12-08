import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { createRequire, findPackageJSON, isBuiltin, registerHooks, type ResolveFnOutput, type ResolveHookContext } from 'node:module';
import { extname, relative } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { paths } from '@rasm/nx/paths';
import { isCallExpression, isExportDeclaration, isExternalModuleReference, isIdentifier, isImportDeclaration, isImportEqualsDeclaration, isNamedExports, isNamedImports, isStringLiteral, type Node, SyntaxKind } from '@typescript/native/ast';
import { API } from '@typescript/native/sync';
import { Array, Cause, Data, Effect, Match, Option, Record, Result, Schema, String, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ClosureState {
    readonly seen: ReadonlySet<string>;
    readonly loaded: readonly string[];
    readonly discovered: readonly string[];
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

registerHooks({
    resolve: (specifier, context, nextResolve) => {
        resolveHook.next = nextResolve;
        return specifier === PROBE_SPECIFIER ? { url: 'data:text/javascript,', shortCircuit: true } : nextResolve(specifier, context);
    },
});

class Closure extends Data.Class<{
    readonly api: API;
    readonly esm: ResolveNext | null;
    readonly workspaceRoot: string;
    readonly projectRoot: string;
    readonly sdksRoot: string | undefined;
    readonly workspacePackages: Record.ReadonlyRecord<string, { readonly root: string; readonly entry?: string | undefined }>;
}> {
    #sdk(at: string) {
        return this.sdksRoot !== undefined && isInsideFolder(this.sdksRoot, at);
    }

    missing(state: ClosureState, at: string): ClosureState {
        return Match.value({ isSdk: this.#sdk(at), isSelf: isInsideFolder(this.projectRoot, at) }).pipe(
            Match.when({ isSdk: true }, () => state),
            Match.when({ isSelf: true }, () => ({ ...state, needsSelfBuild: true })),
            Match.orElse(() => ({ ...state, needsDepBuild: true })),
        );
    }

    resolved(state: ClosureState, { file, specifier, parent }: { readonly file: string; readonly specifier: string; readonly parent: string }): ClosureState {
        const at = real(file);
        return Match.value({ isExternal: !isInsideFolder(this.workspaceRoot, at) || at.split(/[/\\]/u).includes('node_modules'), isSdk: this.#sdk(at), exists: existsSync(at), seen: state.seen.has(at) }).pipe(
            Match.when({ isExternal: true }, () =>
                addPackage(
                    state,
                    Option.fromUndefinedOr(safeFindPackageJson(specifier, parent)).pipe(
                        Option.flatMap((manifest) => Result.try(() => readFileSync(manifest, 'utf-8')).pipe(Result.flatMap(Schema.decodeResult(PackageName)), Option.getSuccess)),
                        Option.match({ onNone: () => packageNameFromSpecifier(specifier), onSome: ({ name }) => name }),
                    ),
                ),
            ),
            Match.when({ isSdk: true }, () => state),
            Match.when({ exists: false }, () => this.missing(state, at)),
            Match.when({ seen: true }, () => state),
            Match.orElse(() => ({ ...state, seen: new Set([...state.seen, at]), loaded: [...state.loaded, at], discovered: CODE_EXTENSIONS.has(extname(at)) ? [...state.discovered, at] : state.discovered })),
        );
    }

    unresolved(state: ClosureState, { specifier, parent }: { readonly specifier: string; readonly parent: string }): ClosureState {
        const pkgName = packageNameFromSpecifier(specifier);
        return Match.value({ isSdk: this.#sdk(parent), isRelative: specifier.startsWith('.') || specifier.startsWith('#') }).pipe(
            Match.when({ isSdk: true }, () => state),
            Match.when({ isRelative: true }, () => this.missing(state, parent)),
            Match.orElse(() =>
                Option.match(Record.get(this.workspacePackages, pkgName), {
                    onNone: () => addPackage(state, pkgName),
                    onSome: ({ entry }) => (specifier === pkgName && entry !== undefined && existsSync(entry) ? this.resolved(state, { file: entry, specifier, parent }) : { ...state, needsDepBuild: true }),
                }),
            ),
        );
    }

    step(state: ClosureState, current: string): ClosureState {
        const parentURL = pathToFileURL(current).href;
        return Result.match(CODE_EXTENSIONS.has(extname(current)) ? Result.try(() => readFileSync(current, 'utf-8')) : Result.failVoid, {
            onFailure: () => state,
            onSuccess: (text) => {
                using retained = this.api.createSourceFile(current, text);
                return Array.dedupe(collectSpecifiers(retained.sourceFile))
                    .filter((specifier) => !isBuiltin(specifier))
                    .reduce(
                        (running, specifier) =>
                            Option.fromNullishOr(this.esm).pipe(
                                Option.flatMap((resolve) => Option.getSuccess(Result.try(() => resolve(specifier, { parentURL, conditions: ['node', 'import'] })))),
                                Option.match({
                                    onSome: ({ url }) => Option.fromUndefinedOr(url.startsWith('file:') ? safeFileUrlToPath(url) : undefined),
                                    onNone: () => Option.getSuccess(Result.try(() => createRequire(current).resolve(specifier))),
                                }),
                                Option.match({
                                    onSome: (file) => this.resolved(running, { file, specifier, parent: current }),
                                    onNone: () => this.unresolved(running, { specifier, parent: current }),
                                }),
                            ),
                        state,
                    );
            },
        });
    }

    walk(state: ClosureState): ClosureState {
        return Array.match(state.discovered, {
            onEmpty: () => state,
            onNonEmpty: (files) => this.walk(files.reduce<ClosureState>((held, file) => this.step(held, file), { ...state, discovered: [] })),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const real = (at: string) =>
    Result.getOrElse(
        Result.try(() => realpathSync(at)),
        () => at,
    );
const safeFindPackageJson = UndefinedOr.liftThrowable(findPackageJSON);
const safeFileUrlToPath = UndefinedOr.liftThrowable(fileURLToPath);
const isInsideFolder = (folder: string, target: string) => paths.isContained(relative(folder, target));
const addPackage = (state: ClosureState, pkgName: string): ClosureState => ({ ...state, packages: new Set([...state.packages, pkgName]) });
const packageNameFromSpecifier = (specifier: string): string => {
    const parts = specifier.split('/');
    return specifier.startsWith('@') ? parts.slice(0, 2).join('/') : (parts[0] ?? specifier);
};

const collectSpecifiers = (node: Node): readonly string[] => [
    ...Option.toArray(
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
        ),
    ),
    ...[...node.childrenIter()].flatMap(collectSpecifiers),
];

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = ({
    entry,
    workspaceRoot,
    projectRoot,
    sdksRoot,
    workspacePackages = {},
}: {
    readonly entry: string;
    readonly workspaceRoot: string;
    readonly projectRoot: string;
    readonly sdksRoot?: string;
    readonly workspacePackages?: Record.ReadonlyRecord<string, { readonly root: string; readonly entry?: string | undefined }>;
}) =>
    existsSync(entry)
        ? Effect.gen(function* () {
              const esm = resolveHook.next ?? (yield* Effect.tryPromise({ try: () => import(PROBE_SPECIFIER), catch: (cause) => new Cause.UnknownError(cause, 'Failed to initialize Node ESM resolve hook') }).pipe(Effect.map(() => resolveHook.next)));
              const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: workspaceRoot })));
              const start = real(entry);
              const final = new Closure({ api, esm, workspaceRoot: real(workspaceRoot), projectRoot: real(projectRoot), sdksRoot: UndefinedOr.map(sdksRoot, real), workspacePackages }).walk({
                  seen: new Set([start]),
                  loaded: [start],
                  discovered: [start],
                  packages: new Set(),
                  needsSelfBuild: false,
                  needsDepBuild: false,
              });
              return { exists: true, needsSelfBuild: final.needsSelfBuild, needsDepBuild: final.needsDepBuild, packages: Array.fromIterable(final.packages).toSorted(), loaded: Array.dedupe(final.loaded) };
          }).pipe(Effect.scoped)
        : Effect.succeed({ exists: false, needsSelfBuild: true, needsDepBuild: false, packages: Array.empty<string>(), loaded: Array.empty<string>() });

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
