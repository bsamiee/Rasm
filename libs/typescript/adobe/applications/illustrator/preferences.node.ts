import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { Effect, FileSystem, Option, Path, Record, Schema } from 'effect';
import { Dictionary } from '#/dictionary.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRunConfig = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)));

const readIllustratorPreferences = Effect.fnUntraced(function* <S extends Schema.Constraint>(application: Pick<typeof AdobeInstallation.Application.Type, 'url' | 'channel' | 'version'>, schema: S) {
    const decodePreferences = Schema.decodeEffect(Dictionary.pipe(Schema.decodeTo(schema)));
    const [path, files, { settings }] = yield* Effect.all([Path.Path, FileSystem.FileSystem, AdobeInstallation]);
    const [runConfigs, preferenceFiles] = yield* Effect.all([settings(application, '*/.runConfig'), settings(application, '*/Adobe Illustrator {Prefs,環境設定}')]);
    const matching = yield* Effect.filter(runConfigs, (file) =>
        files.readFileString(file).pipe(
            Effect.flatMap(decodeRunConfig),
            Effect.map((versions) => Option.exists(application.version, (version) => Record.has(versions, version))),
        ),
    );
    const folders = new Set(matching.map(path.dirname));
    return yield* Effect.forEach(
        preferenceFiles.filter((file) => folders.has(path.dirname(file))),
        (file) =>
            files.readFileString(file).pipe(
                Effect.flatMap(decodePreferences),
                Effect.map((preferences) => ({ folder: path.dirname(file), preferences })),
            ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readIllustratorPreferences };
