import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const INCLUDE = /^[ \t]*#[ \t]*(?:include|import|embed)[ \t]*["<](?<path>[^">\n]+)[">]/gmv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Includes = (root: string) => {
    const texts = new Map<string, readonly string[]>();
    const included = (file: string) => texts.getOrInsertComputed(file, (path) => [...readFileSync(join(root, path), 'utf8').matchAll(INCLUDE)].flatMap(({ groups }) => groups?.['path'] ?? []));
    return (file: string, search: readonly string[]): readonly string[] =>
        Reach.from([file], (at) =>
            included(at).flatMap(
                (path) =>
                    [dirname(at), ...search]
                        .values()
                        .map((folder) => join(folder, path))
                        .filter((candidate) => NxWorkspace.isContained(candidate) && existsSync(join(root, candidate)))
                        .take(1)
                        .toArray(),
            ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Includes };
