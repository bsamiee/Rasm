import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { createRequire, isBuiltin, registerHooks, type ResolveFnOutput, type ResolveHookContext } from 'node:module';
import { extname, join, relative } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { NxWorkspace } from '@rasm/nx/workspace';
import { isCallExpression, isExportDeclaration, isExternalModuleReference, isIdentifier, isImportDeclaration, isImportEqualsDeclaration, isNamedExports, isNamedImports, isStringLiteral, type Node, SyntaxKind } from '@typescript/native/ast';
import { API } from '@typescript/native/sync';
import { Array, Cause, Effect, Match, Option, type Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Closure {
    readonly loaded: ReadonlySet<string>;
    readonly discovered: readonly string[];
    readonly packages: ReadonlySet<string>;
    readonly needsSelfBuild: boolean;
    readonly needsDepBuild: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CODE_EXTENSIONS = new Set(['.ts', '.mts', '.cts', '.js', '.mjs', '.cjs']);
const PROBE_SPECIFIER = '__nx_pulumi_esm_resolve_probe__';

// --- [MODELS] --------------------------------------------------------------------------

const PackageManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.optionalKey(Schema.NonEmptyString), exports: Schema.optionalKey(Schema.Unknown) }));

// --- [SERVICES] ------------------------------------------------------------------------

const resolveHook: { next?: (specifier: string, context?: Partial<ResolveHookContext>) => ResolveFnOutput } = {};

registerHooks({
    resolve: (specifier, context, nextResolve) => {
        resolveHook.next = nextResolve;
        return specifier === PROBE_SPECIFIER ? { url: 'data:text/javascript,', shortCircuit: true } : nextResolve(specifier, context);
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const real = (at: string) => UndefinedOr.liftThrowable((path: string) => realpathSync(path))(at) ?? at;

const within = (folder: string | undefined) => (at: string) => folder !== undefined && NxWorkspace.isContained(relative(folder, at));

const readManifest = (file: string | undefined) => Option.fromUndefinedOr(file).pipe(Option.flatMap((at) => Result.try(() => readFileSync(at, 'utf-8')).pipe(Result.flatMap(Schema.decodeResult(PackageManifest)), Option.getSuccess)));

const packageName = (specifier: string) =>
    specifier
        .split('/')
        .slice(0, specifier.startsWith('@') ? 2 : 1)
        .join('/');

const packaged = (closure: Closure, specifier: string, manifest?: string): Closure => ({
    ...closure,
    packages: new Set([
        ...closure.packages,
        readManifest(manifest).pipe(
            Option.flatMapNullishOr(Struct.get('name')),
            Option.getOrElse(() => packageName(specifier)),
        ),
    ]),
});

const literal = (node: Node | undefined): readonly string[] => (node !== undefined && isStringLiteral(node) && String.isNonEmpty(node.text) ? [node.text] : []);

const typeOnly = (elements: readonly { readonly isTypeOnly: boolean }[]) => elements.length > 0 && elements.every(({ isTypeOnly }) => isTypeOnly);

const collectSpecifiers = (node: Node): readonly string[] => [
    ...Match.value(node).pipe(
        Match.when(isImportDeclaration, ({ importClause, moduleSpecifier }) =>
            importClause?.phaseModifier === SyntaxKind.TypeKeyword || (importClause?.name === undefined && importClause?.namedBindings !== undefined && isNamedImports(importClause.namedBindings) && typeOnly(importClause.namedBindings.elements)) ? [] : literal(moduleSpecifier),
        ),
        Match.when(isExportDeclaration, ({ isTypeOnly, exportClause, moduleSpecifier }) => (isTypeOnly || (exportClause !== undefined && isNamedExports(exportClause) && typeOnly(exportClause.elements)) ? [] : literal(moduleSpecifier))),
        Match.when(isImportEqualsDeclaration, ({ isTypeOnly, moduleReference }) => (!isTypeOnly && isExternalModuleReference(moduleReference) ? literal(moduleReference.expression) : [])),
        Match.when(isCallExpression, ({ expression, arguments: [first, ...rest] }) => (expression.kind === SyntaxKind.ImportKeyword || (isIdentifier(expression) && expression.text === 'require' && rest.length === 0) ? literal(first) : [])),
        Match.orElse(() => []),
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
    generated = [],
}: {
    readonly entry: string;
    readonly workspaceRoot: string;
    readonly projectRoot: string;
    readonly sdksRoot?: string;
    readonly workspacePackages?: Record.ReadonlyRecord<string, string>;
    readonly generated?: readonly string[];
}) =>
    existsSync(entry)
        ? Effect.gen(function* () {
              const esm = yield* Effect.fromNullishOr(resolveHook.next ?? (yield* Effect.tryPromise({ try: () => import(PROBE_SPECIFIER), catch: (cause) => new Cause.UnknownError(cause, 'Failed to initialize Node ESM resolve hook') }).pipe(Effect.map(() => resolveHook.next))));
              const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: workspaceRoot })));
              const workspace = real(workspaceRoot);
              const project = real(projectRoot);
              const sdks = UndefinedOr.map(sdksRoot, real);
              const start = real(entry);
              const missing = (closure: Closure, at: string): Closure =>
                  Match.value({ sdk: within(sdks)(at), self: within(project)(at) }).pipe(
                      Match.when({ sdk: true }, () => closure),
                      Match.when({ self: true }, () => ({ ...closure, needsSelfBuild: true })),
                      Match.orElse(() => ({ ...closure, needsDepBuild: true })),
                  );
              const resolve = (specifier: string, from: string) =>
                  Result.try(() => fileURLToPath(esm(specifier, { parentURL: pathToFileURL(from).href, conditions: ['node', 'import'] }).url)).pipe(
                      Result.orElse(() => Result.try(() => createRequire(from).resolve(specifier))),
                      Option.getSuccess,
                  );
              const resolved = (closure: Closure, { file, specifier, parent }: { readonly file: string; readonly specifier: string; readonly parent: string }): Closure => {
                  const at = real(file);
                  return Match.value({ external: !NxWorkspace.isWorkspacePath(relative(workspace, at)), sdk: within(sdks)(at), exists: existsSync(at), seen: closure.loaded.has(at) }).pipe(
                      Match.when({ external: true }, () => packaged(closure, specifier, NxWorkspace.findManifest(specifier, parent))),
                      Match.when({ sdk: true }, () => closure),
                      Match.when({ exists: false }, () => missing(closure, at)),
                      Match.when({ seen: true }, () => closure),
                      Match.orElse(() => ({ ...closure, loaded: new Set([...closure.loaded, at]), discovered: CODE_EXTENSIONS.has(extname(at)) ? [...closure.discovered, at] : closure.discovered })),
                  );
              };
              const walk = (closure: Closure): Closure =>
                  Array.match(closure.discovered, {
                      onEmpty: () => closure,
                      onNonEmpty: (discovered) =>
                          walk(
                              discovered.reduce<Closure>(
                                  (held, current) =>
                                      Result.match(CODE_EXTENSIONS.has(extname(current)) ? Result.try(() => readFileSync(current, 'utf-8')) : Result.failVoid, {
                                          onFailure: () => held,
                                          onSuccess: (text) => {
                                              using retained = api.createSourceFile(current, text);
                                              return Array.dedupe(collectSpecifiers(retained.sourceFile))
                                                  .filter((specifier) => !isBuiltin(specifier))
                                                  .reduce(
                                                      (running, specifier) =>
                                                          Option.match(resolve(specifier, current), {
                                                              onSome: (file) => resolved(running, { file, specifier, parent: current }),
                                                              onNone: () => {
                                                                  const name = packageName(specifier);
                                                                  return Match.value({ sdk: within(sdks)(current), relative: specifier.startsWith('.') || specifier.startsWith('#'), generated: within(project)(current) && generated.includes(name), root: workspacePackages[name] }).pipe(
                                                                      Match.when({ sdk: true }, () => running),
                                                                      Match.when({ relative: true }, () => missing(running, current)),
                                                                      Match.when({ generated: true }, () => running),
                                                                      Match.when({ root: Match.string }, ({ root }) => {
                                                                          const manifest = join(root, 'package.json');
                                                                          const main = Option.orElse(resolve(name, manifest), () =>
                                                                              readManifest(manifest).pipe(
                                                                                  Option.filter(({ exports }) => exports === undefined),
                                                                                  Option.flatMap(() => resolve(root, manifest)),
                                                                              ),
                                                                          );
                                                                          return Option.match(specifier === name ? main : Option.none(), {
                                                                              onNone: () => ({ ...running, needsDepBuild: true }),
                                                                              onSome: (file) => resolved(running, { file, specifier, parent: current }),
                                                                          });
                                                                      }),
                                                                      Match.orElse(() => packaged(running, specifier)),
                                                                  );
                                                              },
                                                          }),
                                                      held,
                                                  );
                                          },
                                      }),
                                  { ...closure, discovered: [] },
                              ),
                          ),
                  });
              const { loaded, packages, needsSelfBuild, needsDepBuild } = walk({ loaded: new Set([start]), discovered: [start], packages: new Set(), needsSelfBuild: false, needsDepBuild: false });
              return { needsSelfBuild, needsDepBuild, packages: [...packages].toSorted(), loaded: [...loaded] };
          }).pipe(Effect.scoped)
        : Effect.succeed({ needsSelfBuild: true, needsDepBuild: false, packages: Array.empty<string>(), loaded: Array.empty<string>() });

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
