import { posix, relative } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { Array, Effect } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { NxError } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const inside = (folder: string) => (file: string) => isContainedRelativePath(relative(folder, file));

const within = (at: string) => isContainedRelativePath(at) && !normalizePath(at).split('/').includes('node_modules');

const based = (glob: string) => posix.normalize(Array.takeWhile(glob.split('/'), (segment) => escapeGlob(segment) === segment).join('/'));

const globbed = (root: string, patterns: readonly string[], exclude: readonly string[] = []) => Effect.tryPromise({ try: () => (patterns.length === 0 ? Promise.resolve([]) : globWithWorkspaceContext(root, [...patterns], [...exclude])), catch: NxError.of({ _tag: 'Failed', step: 'glob' }, root) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { based, globbed, inside, within };
