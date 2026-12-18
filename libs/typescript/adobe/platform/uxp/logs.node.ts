import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Array, Effect, FileSystem, Option, Order, String } from 'effect';
import { UxpPackage } from '#/package.node';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORDS = new Intl.Segmenter('en', { granularity: 'word' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const words = (text: string) =>
    new Set(
        Iterator.from(WORDS.segment(text))
            .filter(({ isWordLike }) => isWordLike === true)
            .map(({ segment }) => segment),
    );
const findUxpLogs = Effect.fnUntraced(function* ({ name, version }: { readonly name: string; readonly version: Option.Option<string> }) {
    const [files, { home }] = yield* Effect.all([FileSystem.FileSystem, UxpPackage.Machine]);
    const root = join(home, 'Library', 'Logs', 'Adobe');
    const entries = yield* files.readDirectory(root).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const targetWords = words(name);
    const matches = entries.filter((entry) => {
        const entryWords = words(entry);
        return entryWords.size > 0 && entryWords.isSubsetOf(targetWords);
    });
    const nested = Option.match(version, { onNone: () => [''], onSome: (release) => [release.split('.', 2).join('.'), ''] });
    const candidates = Array.match(matches, { onEmpty: Array.empty<string>, onNonEmpty: (found) => Array.map(nested, (folder) => join(root, Array.max(found, Order.mapInput(Order.Number, String.length)), folder)) });
    const folder = yield* Effect.findFirst(candidates, files.exists);
    return Option.match(folder, { onNone: Array.empty, onSome: (found) => [{ url: pathToFileURL(found), glob: 'UXPLogs_*.log' }] });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { findUxpLogs };
