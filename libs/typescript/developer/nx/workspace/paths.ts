import { existsSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, isAbsolute, join, posix, relative } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { Array, Option, Result, Schema, UndefinedOr } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { NxError } from '#/errors';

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

const normalizeRoot = (root: string): string => posix.normalize(normalizePath(root)).replace(/\/+$/u, '') || '.';

const ancestors = (at: string): readonly string[] =>
    Array.unfold(isAbsolute(at) ? at : normalizeRoot(at), (path) => {
        const parent = (isAbsolute(path) ? dirname : posix.dirname)(path);
        return parent === path ? Option.none() : Option.some([parent, parent] as const);
    });

const readPackageManifest = (moduleUrl: string): PackageManifest =>
    Option.fromUndefinedOr(findManifest(moduleUrl)).pipe(
        Result.fromOption(() => NxError.of({ _tag: 'Missing', expected: 'package.json' }, moduleUrl)),
        Result.flatMap((manifest) => Schema.decodeUnknownResult(PackageManifest)(createRequire(moduleUrl)(manifest))),
        Result.getOrThrow,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const paths = {
    WORKSPACE_MANIFESTS: ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const,
    library: readPackageManifest(import.meta.url),
    dataDirectory: (workspaceRoot: string): string => workspaceDataDirectoryForWorkspace(workspaceRoot),
    findManifest,
    isContained,
    isWorkspacePath: (relativePath: string): boolean => isContained(relativePath) && !normalizePath(relativePath).split('/').includes('node_modules'),
    normalizeRoot,
    ancestors,
    ancestorsOrSelf: (at: string): readonly string[] => [at, ...ancestors(at)],
    relativize: (workspaceRoot: string, absolutePath: string): string => normalizePath(relative(workspaceRoot, absolutePath)) || '.',
    fileset: (path: string, ...globs: readonly string[]): string => posix.join('{workspaceRoot}', escapeGlob(path), ...globs),
    hasConfig: (folder: string, tool: string): boolean => ['ts', 'mts', 'cts', 'js', 'mjs', 'cjs'].some((extension) => existsSync(join(folder, `${tool}.config.${extension}`))),
    projectAt: (root: string): string => `directory:${escapeGlob(root)}`,
    readPackageManifest,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { paths };
