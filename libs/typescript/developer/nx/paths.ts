import { createRequire, findPackageJSON } from 'node:module';
import { isAbsolute, posix, relative } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { Array, Option, Result, Schema, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE_MANIFESTS = ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const PackageManifest = Schema.Struct({
    name: Schema.NonEmptyString,
    version: Schema.optionalKey(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const findManifest = UndefinedOr.liftThrowable(findPackageJSON);

const isContained = (relativePath: string): boolean => relativePath === '' || (!isAbsolute(relativePath) && !posix.isAbsolute(relativePath) && relativePath !== '..' && !relativePath.startsWith('../') && !relativePath.startsWith('..\\'));

const isWorkspacePath = (relativePath: string): boolean => isContained(relativePath) && !normalizePath(relativePath).split('/').includes('node_modules');

const normalizeRoot = (root: string): string => posix.normalize(normalizePath(root)).replace(/\/+$/u, '') || '.';

const ancestors = (at: string): readonly string[] => [
    ...Array.unfold(posix.dirname(normalizePath(at).replace(/\/+$/u, '')), (dir) => {
        const parent = posix.dirname(dir);
        return parent === dir ? Option.none() : Option.some([dir, parent] as const);
    }),
    '.',
];

const relativize = (workspaceRoot: string, absolutePath: string): string => normalizePath(relative(workspaceRoot, absolutePath)) || '.';

const readManifest = (specifier: string, fromUrl: string = import.meta.url) => Result.getOrThrow(Schema.decodeUnknownResult(PackageManifest)(createRequire(fromUrl)(specifier)));

const readPackageManifest = (moduleUrl: string) => {
    const manifest = findManifest(moduleUrl);
    if (manifest === undefined) {
        throw new Error(`No package.json found for module ${moduleUrl}`);
    }
    return readManifest(manifest, moduleUrl);
};

const readPackageName = (moduleUrl: string): string => readPackageManifest(moduleUrl).name;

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
    relativize,
    readPackageName,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { paths };
