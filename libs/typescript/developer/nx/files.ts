import { posix, relative } from 'node:path';
import { layer } from '@effect/platform-node/NodePath';
import { escapeGlob } from '@nx/devkit';
import { getFilesInDirectoryUsingContext, globWithWorkspaceContext } from '@nx/devkit/internal';
import { Array, Effect, Option, Path, Predicate } from 'effect';
import { NxError } from '#/runtime';

// --- [SERVICES] ------------------------------------------------------------------------

const hostPath = Path.Path.pipe(Effect.service, Effect.provide(layer), Effect.runSync);

// --- [OPERATIONS] ----------------------------------------------------------------------

const inside = (folder: string) => (file: string) => Option.isSome(hostPath.resolveWithin(folder, hostPath.relative(folder, file)));

const below = (folder: string) => Predicate.and(inside(folder), (file: string) => relative(folder, file) !== '');

const child = (root: string) => (at: string) => posix.relative(root, posix.dirname(at)) === '';

const within = (at: string) => inside('.')(at) && !at.split('/').includes('node_modules');

const contains = (folder: string) => {
    const pattern = new RegExp(`^${folder.split('{projectName}').map(RegExp.escape).join('.+')}(?:/|$)`, 'u');
    return (at: string) => pattern.test(at);
};

const above = (folder: string): readonly string[] =>
    Array.unfold(
        Option.some(folder),
        Option.map((at: string) => [at, Option.liftPredicate(posix.dirname(at), (up) => up !== at)] as const),
    );

const based = (output: string) => Array.takeWhile(output.split('/'), (segment) => escapeGlob(segment) === segment).join('/');

const globbed = (root: string, patterns: readonly string[], exclude: readonly string[] = []) => Effect.tryPromise({ try: () => globWithWorkspaceContext(root, [...patterns], [...exclude]), catch: NxError.of({ _tag: 'Failed', step: 'glob' }, root) });

const listed = (root: string, folder: string) => Effect.tryPromise({ try: () => getFilesInDirectoryUsingContext(root, folder), catch: NxError.of({ _tag: 'Failed', step: 'list' }, folder) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { above, based, below, child, contains, globbed, inside, listed, within };
