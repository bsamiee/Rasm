import { formatFiles, readJson, type Tree, writeJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { run } from '@rasm/nx/runtime';
import { Effect, Equal, Option, Order, Path, Predicate, Record, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Row {
    readonly name: string;
    readonly source: unknown;
    readonly policy?: unknown;
}
interface Marketplace {
    readonly name: string;
    readonly plugins: readonly Row[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLAUDE = '.claude-plugin/marketplace.json';
const HARNESSES = { [CLAUDE]: ['shared', 'claude'], '.agents/plugins/marketplace.json': ['shared', 'codex'] } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = Effect.fnUntraced(function* (tree: Tree) {
    const path = yield* Path.Path;
    const held = readJson<Marketplace>(tree, CLAUDE);
    const released = Record.fromIterableBy(
        held.plugins.filter(({ source }) => !Predicate.isString(source)),
        Struct.get('name'),
    );
    const rows = (folder: string) =>
        tree
            .children(path.join('plugins', folder))
            .filter((name) => !tree.isFile(path.join('plugins', folder, name)))
            .map((name): Row => Option.match(Record.get(released, name), { onNone: () => ({ name, source: `./${path.join('plugins', folder, name)}` }), onSome: (row) => Struct.omit(row, ['policy']) }));
    const written = Record.toEntries(HARNESSES).flatMap(([at, folders]) => {
        const document = { ...Struct.omit(held, ['plugins']), plugins: folders.flatMap(rows).toSorted(Order.mapInput(Order.String, Struct.get('name'))) };
        return tree.exists(at) && Equal.equals(readJson(tree, at), document) ? [] : [{ at, document }];
    });
    written.forEach(({ at, document }) => writeJson(tree, at, document));
    yield* Effect.promise(() => formatFiles(tree));
    return { outOfSyncMessage: 'Marketplace files list other plugins than the folders under plugins/ their harness reads', outOfSyncDetails: written.map(Struct.get('at')) } satisfies SyncGeneratorResult;
}, run);

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
