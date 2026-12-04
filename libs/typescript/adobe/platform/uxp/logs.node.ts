import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Array, Effect, FileSystem, Option, Order, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLOB = 'UXPLogs_*.log';
const WORDS = new Intl.Segmenter('en', { granularity: 'word' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const words = (text: string) =>
    new Set(
        Iterator.from(WORDS.segment(text))
            .filter(({ isWordLike }) => isWordLike === true)
            .map(({ segment }) => segment),
    );
const findUxpLogs = Effect.fnUntraced(function* ({ name, version }: { readonly name: string; readonly version: Option.Option<string> }) {
    const files = yield* FileSystem.FileSystem;
    const root = join(homedir(), 'Library', 'Logs', 'Adobe');
    const entries = yield* files.readDirectory(root).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const targetWords = words(name);
    const matches = entries.filter((entry) => {
        const entryWords = words(entry);
        return entryWords.size > 0 && entryWords.isSubsetOf(targetWords);
    });
    if (!Array.isReadonlyArrayNonEmpty(matches)) {
        return Array.empty<{ readonly url: URL; readonly glob: string }>();
    }
    const hostFolder = join(root, Array.max(matches, Order.mapInput(Order.Number, String.length)));
    const versionFolder = Option.map(version, (release) => join(hostFolder, release.split('.').slice(0, 2).join('.'))).pipe(Option.filter((candidate) => candidate !== hostFolder));
    const folder = Option.isSome(versionFolder) && (yield* files.exists(versionFolder.value)) ? versionFolder.value : hostFolder;
    return [{ url: pathToFileURL(folder), glob: GLOB }];
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { findUxpLogs };
