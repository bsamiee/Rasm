import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Formatter, Option, Path, Record } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const installIllustrator = Effect.fnUntraced(function* (settings: Record.ReadonlyRecord<string, string>, presets: Record.ReadonlyRecord<string, string> = {}) {
    const path = yield* Path.Path;
    const installation = { name: 'Adobe Illustrator', version: '31.1.0', locale: 'en_US', preferences: 'Preferences' };
    const application = path.join('Applications', `${installation.name} (Beta)`);
    const folder = path.join(installation.preferences, `${installation.name} ${installation.version} Beta Settings`, installation.locale);
    const root = yield* temporaryFolder({
        [path.join(folder, '.runConfig')]: Formatter.formatJson({ [installation.version]: {} }),
        ...Record.mapKeys(settings, (name) => path.join(folder, name)),
        ...Record.mapKeys(presets, (name) => path.join(application, 'Presets.localized', installation.locale, 'Keyboard Shortcuts', name)),
    });
    return { product: { url: yield* path.toFileUrl(path.join(root, application, `${installation.name}.app/`)), channel: Option.some('beta' as const), version: Option.some(installation.version) }, preferences: path.join(root, installation.preferences), settings: path.join(root, folder) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { installIllustrator };
