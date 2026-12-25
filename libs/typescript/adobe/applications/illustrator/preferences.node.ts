import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Effect, FileSystem, Option, Path, Record, Schema } from 'effect';
import { Dictionary } from '#/dictionary.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRunConfig = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)));
const decodePreferences = Schema.decodeEffect(
    Dictionary.pipe(
        Schema.decodeTo(Schema.Struct({ plugin: Schema.Struct({ KBSCShortcutFile: Schema.optionalKey(Schema.Struct({ IsPreset: Schema.Literals(['1', '0']).transform([true, false]), FileName: Schema.StringFromHex })), AIMCPServer: Schema.optionalKey(Schema.Struct({ AuthToken: Schema.StringFromHex })) }) })),
    ),
);

const readPreferences = Effect.fnUntraced(function* (product: Parameters<typeof PreferencesFolder.findFiles>[0] & Pick<Installation, 'version'>) {
    const [path, files, configs] = yield* Effect.all([Path.Path, FileSystem.FileSystem, PreferencesFolder.findFiles(product, '*/.runConfig')]);
    const ran = yield* Effect.filter(configs, (file) =>
        files.readFileString(file).pipe(
            Effect.flatMap(decodeRunConfig),
            Effect.map((versions) => Option.exists(product.version, (version) => Record.has(versions, version))),
        ),
    );
    return yield* Effect.forEach(ran.map(path.dirname), (folder) =>
        files.readFileString(path.join(folder, 'Adobe Illustrator Prefs')).pipe(
            Effect.flatMap(decodePreferences),
            Effect.map(({ plugin }) => ({ folder, plugin })),
        ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readPreferences };
