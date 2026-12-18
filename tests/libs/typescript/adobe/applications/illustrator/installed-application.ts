import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { Effect, FileSystem, Option, Path, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRESET = new URL('fixtures/', import.meta.url);
const BUNDLE = 'Applications/Adobe Illustrator (Beta)/Adobe Illustrator.app/';

// --- [OPERATIONS] ----------------------------------------------------------------------

const installation = (url: URL) => ({ url, channel: Option.some('beta' as const), version: Option.some('31.1.0') });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Fixture = {
    preset: { product: installation(new URL(BUNDLE, PRESET)), preferences: fileURLToPath(new URL('Preferences', PRESET)) },
    settings: 'Preferences/Adobe Illustrator 31.1.0 Beta Settings/en_US',
    ran: '{"31.1.0":{}}',
    layout: Effect.fnUntraced(function* (entries: Readonly<Record<string, string>>) {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const root = yield* files.makeTempDirectoryScoped();
        yield* Effect.forEach(
            Record.toEntries(entries),
            ([relative, contents]) => {
                const file = path.join(root, relative);
                return Effect.andThen(files.makeDirectory(path.dirname(file), { recursive: true }), files.writeFileString(file, contents));
            },
            { discard: true },
        );
        return { product: installation(yield* path.toFileUrl(path.join(root, BUNDLE))), preferences: path.join(root, 'Preferences') };
    }, Effect.provide(layer)),
    withPreferences:
        (preferences: string) =>
        <A, E, R>(effect: Effect.Effect<A, E, R>) =>
            effect.pipe(Effect.provideService(PreferencesFolder, preferences), Effect.provide(layer)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixture };
