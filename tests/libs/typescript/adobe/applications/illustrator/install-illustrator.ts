import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Option, Path, Record } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const installIllustrator = Effect.fnUntraced(function* (settings: Record.ReadonlyRecord<string, string>, presets: Record.ReadonlyRecord<string, string> = {}) {
    const path = yield* Path.Path;
    const application = 'Applications/Adobe Illustrator (Beta)';
    const folder = 'Preferences/Adobe Illustrator 31.1.0 Beta Settings/en_US';
    const root = yield* temporaryFolder({ [`${folder}/.runConfig`]: '{"31.1.0":{}}', ...Record.mapKeys(settings, (name) => `${folder}/${name}`), ...Record.mapKeys(presets, (name) => `${application}/Presets.localized/en_US/Keyboard Shortcuts/${name}`) });
    return { product: { url: yield* path.toFileUrl(path.join(root, application, 'Adobe Illustrator.app/')), channel: Option.some('beta' as const), version: Option.some('31.1.0') }, preferences: path.join(root, 'Preferences'), settings: path.join(root, folder) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { installIllustrator };
