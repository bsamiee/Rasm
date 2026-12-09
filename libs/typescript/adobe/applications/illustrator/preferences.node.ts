import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Effect, FileSystem, Function, Option, Path, Record, Schema, Struct } from 'effect';
import { Dictionary } from '#/dictionary.node';

// --- [MODELS] --------------------------------------------------------------------------

const Prefs = Dictionary.pipe(
    Schema.decodeTo(
        Schema.Struct({
            plugin: Schema.Struct({
                KBSCShortcutFile: Schema.optionalKey(Schema.Struct({ IsPreset: Schema.Literals(['1', '0']).transform([true, false]), FileName: Schema.StringFromHex })),
                AIMCPServer: Schema.optionalKey(Schema.Struct({ AuthToken: Schema.StringFromHex })),
            }),
        }),
    ),
);
const RunConfig = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPreferences = Effect.fnUntraced(function* (product: Parameters<typeof PreferencesFolder.findFiles>[0] & Pick<Installation, 'version'>) {
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const ran = Option.match(product.version, { onNone: () => Function.constFalse, onSome: (version) => Record.has(version) });
    const configs = yield* Effect.filter(yield* PreferencesFolder.findFiles(product, '*/.runConfig'), (file) => files.readFileString(file).pipe(Effect.flatMap(Schema.decodeEffect(RunConfig)), Effect.map(ran)));
    return yield* Effect.forEach(configs, (file) => files.readFileString(path.join(path.dirname(file), 'Adobe Illustrator Prefs')).pipe(Effect.flatMap(Schema.decodeEffect(Prefs)), Effect.map(Struct.assign({ folder: path.dirname(file) }))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readPreferences };
