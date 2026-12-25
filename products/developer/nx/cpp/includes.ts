import { readFileSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const INCLUDE = /^[\t ]*#[\t ]*(?:embed|import|include)[\t ]*["<](?<path>[^\n">]+)[">]/gmv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Includes = (root: string) => {
    const texts = new Map<string, readonly string[]>();
    const included = (file: string) => texts.getOrInsertComputed(file, (path) => [...readFileSync(join(root, path), 'utf-8').matchAll(INCLUDE)].flatMap(({ groups }) => groups?.['path'] ?? []));
    return (file: string, search: readonly string[]): readonly string[] =>
        Traversal.from([file], (at) =>
            included(at).flatMap((path) =>
                [dirname(at), ...search]
                    .values()
                    .map((folder) => join(folder, path))
                    .filter((candidate) => NxWorkspace.isContained(candidate) && statSync(join(root, candidate), { throwIfNoEntry: false })?.isFile() === true)
                    .take(1)
                    .toArray(),
            ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Includes };
