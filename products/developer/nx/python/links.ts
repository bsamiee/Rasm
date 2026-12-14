import { lstatSync, opendirSync, readlinkSync } from 'node:fs';
import { join } from 'node:path';
import { argv, stdout } from 'node:process';
import { Iterable, Predicate } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const links = argv.slice(2).flatMap((path) => {
    const root = lstatSync(path, { throwIfNoEntry: false });
    using directory = root?.isDirectory() === true ? opendirSync(path, { recursive: true }) : undefined;
    return root?.isSymbolicLink() === true
        ? [path]
        : Iterator.from(
              Iterable.takeWhile(
                  Iterable.makeBy(() => directory?.readSync()),
                  Predicate.isNotNullish,
              ),
          )
              .filter((entry) => entry.isSymbolicLink())
              .map((entry) => join(entry.parentPath, entry.name))
              .toArray();
});

stdout.write(
    links
        .toSorted()
        .flatMap((path) => [path, readlinkSync(path)])
        .join('\0'),
);
