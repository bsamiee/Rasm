import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Array, Effect, FileSystem, Option, Order, Result, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FOLDER = join(homedir(), 'Library', 'Logs', 'Adobe');
const GLOB = 'UXPLogs_*.log';
const WORDS = new Intl.Segmenter('en', { granularity: 'word' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const words = (text: string) => new Set(Array.filterMap(WORDS.segment(text), ({ isWordLike, segment }) => (isWordLike === true ? Result.succeed(segment) : Result.failVoid)));
const UxpLogs = {
    folders: Effect.fnUntraced(function* ({ name, version }: { readonly name: string; readonly version: Option.Option<string> }) {
        const files = yield* FileSystem.FileSystem;
        const held = yield* files.readDirectory(FOLDER).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
        const named = words(name);
        return yield* Array.match(
            held.filter((each) => words(each).isSubsetOf(named)),
            {
                onEmpty: () => Effect.succeed(Array.empty<{ readonly url: URL; readonly glob: string }>()),
                onNonEmpty: (folders) => {
                    const host = join(FOLDER, Array.max(folders, Order.mapInput(Order.Number, String.length)));
                    const builds = Option.toArray(version).map((stated) => join(host, stated.split('.').slice(0, 2).join('.')));
                    return Effect.map(
                        Effect.filter(builds, (build) => files.exists(build)),
                        (versioned) => [{ url: pathToFileURL(Option.getOrElse(Array.head(versioned), () => host)), glob: GLOB }],
                    );
                },
            },
        );
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpLogs };
