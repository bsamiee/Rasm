import { posix, relative } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { Array, Effect } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';

// --- [OPERATIONS] ----------------------------------------------------------------------

const inside = (folder: string) => (file: string) => isContainedRelativePath(relative(folder, file));

const isWorkspacePath = (at: string) => isContainedRelativePath(at) && !normalizePath(at).split('/').includes('node_modules');

const globParent = (glob: string) => posix.normalize(Array.takeWhile(glob.split('/'), (segment) => escapeGlob(segment) === segment).join('/'));

const globFiles = (root: string, patterns: readonly string[], exclude: readonly string[] = []) => Effect.promise(() => (patterns.length === 0 ? Promise.resolve([]) : globWithWorkspaceContext(root, [...patterns], [...exclude])));

// --- [EXPORTS] -------------------------------------------------------------------------

export { globParent, globFiles, inside, isWorkspacePath };
