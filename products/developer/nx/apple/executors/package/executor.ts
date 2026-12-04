import { basename, dirname, extname, join } from 'node:path';
import { executor, spawn } from '@rasm/nx/runtime';
import { Config, Effect, FileSystem, Option, Schema, Struct } from 'effect';
import { execute as run } from '#/executors/run/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        exports: Schema.Array(Schema.Struct({ archive: Schema.String, run: Schema.NonEmptyArray(Schema.String) }))
            .annotate({ description: 'App archives with the xcodebuild invocations writing them' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        products: Schema.Array(Schema.Struct({ run: Schema.NonEmptyArray(Schema.String), executable: Schema.String, sign: Schema.NonEmptyArray(Schema.String), folder: Schema.String }))
            .annotate({ description: 'SwiftPM executables with their swift build invocations, codesign invocations without --sign <identity> and file, and zip folders' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }).annotate({
        description:
            'Archives each app and builds each SwiftPM executable, signed under Apple Development, and zips them with ditto; where ASC_API_KEY_P8, ASC_API_KEY_ID, and ASC_API_ISSUER_ID are set, signs them under Developer ID Application and notarizes them, each app as a stapled disk image in place of a zip, and fails where syspolicy_check refuses it',
    }),
    function* ({ exports, products, __unparsed__: words }, context) {
        const fs = yield* FileSystem.FileSystem;
        const staging = yield* fs.makeTempDirectoryScoped();
        const [settings, key] = [join(staging, 'ExportOptions.plist'), join(staging, 'AuthKey.p8')];
        const notary = yield* Config.all([Config.String('ASC_API_KEY_P8'), Config.String('ASC_API_KEY_ID'), Config.String('ASC_API_ISSUER_ID')]).pipe(Config.option, Effect.map(Option.toArray));
        yield* fs.writeFileString(settings, '<plist version="1.0"><dict><key>method</key><string>developer-id</string></dict></plist>');
        yield* Effect.forEach(notary, ([secret]) => fs.writeFileString(key, secret, { mode: 0o600 }), { discard: true });
        const submits = notary.map(([, id, issuer]) => ['xcrun', 'notarytool', 'submit', '--wait', '--key', key, '--key-id', id, '--issuer', issuer]);
        yield* Effect.promise(() => run({ runs: exports.map(Struct.get('run')) }, context));
        const applications = yield* Effect.forEach(exports, ({ archive }) => Effect.map(spawn(['plutil', '-extract', 'ApplicationProperties.ApplicationPath', 'raw', '-n', '-o', '-', join(archive, 'Info.plist')], { cwd: context.root }), (application) => ({ archive, application })));
        const archived = applications.flatMap(({ archive, application }) => {
            const [folder, bundle, name] = [dirname(archive), basename(application), basename(application, extname(application))];
            const [volume, image, zip] = [join(staging, name), join(folder, `${name}.dmg`), join(folder, `${name}.zip`)];
            const zipped = submits.length > 0 ? ['rm', '-f', zip] : ['ditto', '-c', '-k', '--keepParent', join(archive, 'Products', application), zip, ...words];
            const imaged = submits.flatMap((submit) => [
                ['xcodebuild', '-exportArchive', '-archivePath', archive, '-exportPath', folder, '-exportOptionsPlist', settings],
                ['ditto', join(folder, bundle), join(volume, bundle)],
                ['ln', '-s', '/Applications', volume],
                ['diskutil', 'image', 'create', 'from', '--volumeName', name, volume, image],
                ['codesign', '--sign', 'Developer ID Application', '--timestamp', image],
                [...submit, image],
                ['xcrun', 'stapler', 'staple', image],
                ['syspolicy_check', 'distribution', image],
            ]);
            return [['rm', '-f', image], zipped, ...imaged];
        });
        const identity = submits.length > 0 ? ['Developer ID Application', '--timestamp'] : ['Apple Development'];
        const built = products.flatMap(({ run: build, executable, sign, folder }) => {
            const [signed, zip] = [join(staging, basename(executable)), join(folder, `${basename(executable)}.zip`)];
            return [build, ['ditto', executable, signed], [...sign, '--sign', ...identity, signed], ['ditto', '-c', '-k', signed, zip, ...words], ...submits.map((submit) => [...submit, zip])];
        });
        yield* Effect.promise(() => run({ runs: [...archived, ...built] }, context));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
