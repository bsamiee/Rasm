import { formatFiles, readJson, type Tree, writeJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { run } from '@rasm/nx/runtime';
import { Effect, Equal, Option, Order, Path, Predicate, Record, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Row {
    readonly name: string;
    readonly source: unknown;
}
interface Marketplace {
    readonly name: string;
    readonly plugins: readonly Row[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARKETPLACE = '.claude-plugin/marketplace.json';
const MANIFESTS = ['.claude-plugin/plugin.json', '.codex-plugin/plugin.json'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = Effect.fnUntraced(function* (tree: Tree) {
    const path = yield* Path.Path;
    const held = readJson<Marketplace>(tree, MARKETPLACE);
    const released = Record.fromIterableBy(
        held.plugins.filter(({ source }) => !Predicate.isString(source)),
        Struct.get('name'),
    );
    const plugins = tree
        .children('plugins')
        .flatMap((harness) => tree.children(path.join('plugins', harness)).map((name) => path.join('plugins', harness, name)))
        .filter((folder) => MANIFESTS.some((manifest) => tree.exists(path.join(folder, manifest))))
        .map((folder): Row => {
            const name = path.basename(folder);
            return Option.getOrElse(Record.get(released, name), () => ({ name, source: `./${folder}` }));
        })
        .toSorted(Order.mapInput(Order.String, Struct.get('name')));
    const document = { ...held, plugins };
    const written = Equal.equals(held, document) ? [] : [MARKETPLACE];
    written.forEach((at) => writeJson(tree, at, document));
    yield* Effect.promise(() => formatFiles(tree));
    return { outOfSyncMessage: 'The marketplace lists other plugins than the plugin folders under plugins/', outOfSyncDetails: written } satisfies SyncGeneratorResult;
}, run);

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
