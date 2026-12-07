import { createRequire, findPackageJSON } from 'node:module';
import { dirname, isAbsolute, posix, relative } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { Array, Option, Result, Schema, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE_MANIFESTS = ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        name: Schema.NonEmptyString,
        version: Schema.optionalKey(Schema.String),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const findManifest = UndefinedOr.liftThrowable(findPackageJSON);

const isContained = (relativePath: string): boolean => relativePath === '' || (!isAbsolute(relativePath) && !posix.isAbsolute(relativePath) && relativePath !== '..' && !relativePath.startsWith('../') && !relativePath.startsWith('..\\'));

const isWorkspacePath = (relativePath: string): boolean => isContained(relativePath) && !normalizePath(relativePath).split('/').includes('node_modules');

const normalizeRoot = (root: string): string => posix.normalize(normalizePath(root)).replace(/\/+$/u, '') || '.';

const ancestors = (at: string): readonly string[] =>
    Array.unfold(normalizeRoot(at), (path) => {
        const parent = posix.dirname(path);
        return parent === path ? Option.none() : Option.some([parent, parent] as const);
    });

const dirChain = (at: string, includeSelf = true): readonly string[] => {
    const start = includeSelf ? at : dirname(at);
    return includeSelf
        ? Array.unfold(Option.some(start), (current) =>
              Option.map(current, (dir) => {
                  const parent = dirname(dir);
                  return [dir, parent === dir ? Option.none() : Option.some(parent)] as const;
              }),
          )
        : Array.unfold(start, (dir) => {
              const parent = dirname(dir);
              return parent === dir ? Option.none() : Option.some([dir, parent] as const);
          });
};

const relativize = (workspaceRoot: string, absolutePath: string): string => normalizePath(relative(workspaceRoot, absolutePath)) || '.';

const readPackageManifest = (moduleUrl: string): PackageManifest =>
    Option.fromUndefinedOr(findManifest(moduleUrl)).pipe(
        Result.fromOption(() => new Error(`No package.json found for module ${moduleUrl}`)),
        Result.flatMap((manifest) => Schema.decodeUnknownResult(PackageManifest)(createRequire(moduleUrl)(manifest))),
        Result.getOrThrow,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const library = readPackageManifest(import.meta.url);

const paths = {
    WORKSPACE_MANIFESTS,
    library,
    findManifest,
    isContained,
    isWorkspacePath,
    normalizeRoot,
    ancestors,
    dirChain,
    relativize,
    readPackageManifest,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { paths };
