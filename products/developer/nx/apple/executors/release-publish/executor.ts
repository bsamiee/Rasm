import { fileURLToPath } from 'node:url';
import { deliver } from '@rasm/nx/deliver';
import { Dry, spawned, Words } from '@rasm/nx/runtime';
import cf from 'cf/package.json' with { type: 'json' };
import { Array, Cause, Config, Effect, FileSystem, Function, Option, Path, Record, Result, Schema, Stream, Struct } from 'effect';
import { Application } from '#/executors/package/executor';
import { APPCAST, NOTARY } from '#/targets';

// --- [MODELS] --------------------------------------------------------------------------

const Publish = Dry.mapFields(
    Struct.assign({
        exports: Schema.Array(
            Schema.Struct({
                archive: Schema.String.annotate({ description: 'The .xcarchive whose app states its Sparkle feed in SUFeedURL, beside the disk image pack--ditto writes of that app' }),
            }),
        ).annotate({ description: 'Archived apps whose disk image gets a Sparkle feed' }),
        __unparsed__: Words,
    }),
).annotate({
    title: 'Release publish',
    hidden: true,
    description: `Signs a Sparkle feed for the disk images beside each archive among the files the target's dependentTasksOutputFiles input matches in the outputs of the tasks it depends on with generate_appcast under the key ${APPCAST.key} holds, pointing at the image's asset on the GitHub release of the project's tag at the checked-out commit, the tag nx release made from the release tag pattern of the project's release group, and uploads it to the R2 bucket ${APPCAST.bucket} names at the path of the app's SUFeedURL with cf r2 objects put, fails naming those outputs where they hold no matching file, and where an archive has no disk image beside it, either variable is unset, or nx release released no version of the project at that commit names what is missing and publishes nothing; runs through nx release publish, a dry run previewing every project`,
});
const Assets = Schema.fromJsonString(Schema.Struct({ assets: Schema.Array(Schema.Struct({ name: Schema.String, url: Schema.URLFromString })) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = deliver(Publish, function* ({ exports, dryRun, __unparsed__: words }, { files, project, root: cwd, tag: latest }) {
    const [fs, path, packed, held] = yield* Effect.all([FileSystem.FileSystem, Path.Path, files, Effect.all(Record.map(APPCAST, (variable) => Effect.map(Config.option(Config.String(variable)), Result.fromOption(Function.constant(variable)))))]);
    const tag = Option.match(latest, { onNone: () => `<tag nx release makes for ${project.name}>`, onSome: Struct.get('tag') });
    const uploaded = Effect.fnUntraced(function* (archive: string, names: Array.NonEmptyReadonlyArray<string>, { key, bucket }: Readonly<Record<keyof typeof APPCAST, string>>) {
        const { ApplicationPath } = yield* Application.read(cwd, archive);
        const feed = yield* Effect.flatMap(spawned(['plutil', '-extract', 'SUFeedURL', 'raw', '-o', '-', path.join(archive, 'Products', ApplicationPath, 'Contents', 'Info.plist')], { cwd }), (stated) => Schema.decodeEffect(Schema.URLFromString)(stated.trim()));
        const { assets } = yield* Effect.flatMap(spawned(['gh', 'release', 'view', tag, '--json', 'assets'], { cwd }), Schema.decodeEffect(Assets));
        const asset = yield* Effect.mapError(Effect.fromOption(Array.findFirst(assets, ({ name }) => name === Array.headNonEmpty(names))), (cause) => new Cause.UnknownError(cause, `${tag} holds no ${Array.headNonEmpty(names)}`));
        const staging = yield* fs.makeTempDirectoryScoped();
        yield* Effect.forEach(names, (name) => fs.copyFile(path.join(cwd, path.dirname(archive), name), path.join(staging, name)), { discard: true });
        yield* spawned(['generate_appcast', '--ed-key-file', '-', '--download-url-prefix', new URL('.', asset.url).href, '-o', path.join(staging, 'appcast.xml'), ...words, staging], { cwd, stdin: Stream.encodeText(Stream.make(key)) });
        yield* spawned([fileURLToPath(new URL(cf.bin.cf, import.meta.resolve('cf/package.json'))), 'r2', 'objects', 'put', feed.pathname.slice(1), '--bucket-name', bucket, '--file', path.join(staging, 'appcast.xml'), '--content-type', 'application/xml'], { cwd });
        return yield* Effect.logInfo(`Published the Sparkle feed of ${names.join(', ')} at ${feed.href}`);
    });
    yield* Effect.forEach(
        exports,
        ({ archive }) =>
            Array.match(
                packed.filter((file) => path.dirname(file) === path.dirname(archive) && path.extname(file) === '.dmg').map((image) => path.basename(image)),
                {
                    onEmpty: () => Effect.logWarning(`Skipped the Sparkle feed of ${archive}: no disk image sits beside it, which pack--ditto writes where ${NOTARY.key}, ${NOTARY.keyId}, and ${NOTARY.issuer} are set`),
                    onNonEmpty: (names) =>
                        Result.match(Result.all(held), {
                            onFailure: () => Effect.logWarning(`Skipped the Sparkle feed of ${names.join(', ')}: ${Array.getFailures(Object.values(held)).join(' and ')} not set`),
                            onSuccess: (keyed) => (dryRun ? Effect.logInfo(`Would publish the Sparkle feed of ${names.join(', ')} for ${tag} through generate_appcast and cf r2 objects put`) : uploaded(archive, names, keyed)),
                        }),
                },
            ),
        { discard: true },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Publish };
