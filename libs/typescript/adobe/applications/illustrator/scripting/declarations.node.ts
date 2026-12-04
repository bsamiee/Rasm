import { join } from 'node:path';
import { Array, Cause, Effect, FileSystem, Option, Order, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DICTIONARIES = join('/', 'Library', 'Application Support', 'Adobe', 'Scripting Dictionaries CC');

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInstalledOmv = Effect.gen(function* () {
    const files = yield* FileSystem.FileSystem;
    const newest = Array.match(Array.filter(yield* files.readDirectory(DICTIONARIES), String.startsWith('Illustrator')), { onEmpty: Option.none, onNonEmpty: (named) => Option.some(Array.max(named, Order.String)) });
    const folder = yield* Effect.fromOption(newest, () => new Cause.NoSuchElementError(`No Illustrator folder under ${DICTIONARIES}: only an Illustrator release installs one`));
    return yield* files.readFileString(join(DICTIONARIES, folder, 'omv.xml'));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readInstalledOmv };
