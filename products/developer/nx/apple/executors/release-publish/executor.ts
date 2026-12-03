import { basename, dirname, extname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { executor, spawn } from '@rasm/nx/runtime';
import cf from 'cf/package.json' with { type: 'json' };
import { Array, Cause, Config, Console, Effect, FileSystem, Function, Option, Predicate, Schema, Stream, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Assets = Schema.fromJsonString(Schema.Struct({ assets: Schema.Array(Schema.Struct({ name: Schema.String, url: Schema.URLFromString })) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints what the run publishes and publishes nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey),
        exports: Schema.Array(Schema.Struct({ archive: Schema.String.annotate({ description: 'The .xcarchive whose app states its Sparkle feed in SUFeedURL, beside the disk image pack--ditto writes of that app' }) })).annotate({ description: 'Archived apps whose disk image gets a Sparkle feed' }),
    }).annotate({
        title: 'Release publish',
        hidden: true,
        description:
            "Signs a Sparkle feed for the disk images beside each archive among the files the target's dependentTasksOutputFiles input matches in the outputs of the tasks it depends on with generate_appcast under the key SPARKLE_ED_PRIVATE_KEY holds, pointing at the image's asset on the GitHub release of the project's tag at the checked-out commit, the tag nx release made from the release tag pattern of the project's release group, and uploads it to the R2 bucket SPARKLE_FEED_BUCKET names at the path of the app's SUFeedURL with cf r2 objects put, fails naming those outputs where they hold no matching file, and where an archive has no disk image beside it, either variable is unset, or nx release released no version of the project at that commit names what is missing and publishes nothing; runs through nx release publish, a dry run previewing every project",
    }),
    function* ({ exports, dryRun, __unparsed__: words }, { files, project, root: cwd, tag: released }) {
        const [latest, fs, packed, [held, missing]] = yield* Effect.all([released, FileSystem.FileSystem, files, Effect.partition(['SPARKLE_ED_PRIVATE_KEY', 'SPARKLE_FEED_BUCKET'], (variable) => Effect.mapError(Config.String(variable), Function.constant(variable)))]);
        const tag = Option.match(latest, { onNone: () => `<tag nx release makes for ${project.name}>`, onSome: Struct.get('tag') });
        yield* Effect.forEach(
            exports,
            Effect.fnUntraced(function* ({ archive }) {
                const folder = dirname(archive);
                const images = packed.filter((file) => dirname(file) === folder && extname(file) === '.dmg').map((file) => basename(file));
                const named = images.join(', ');
                if (!Array.isArrayNonEmpty(images)) {
                    return yield* Console.log(`Skipped the Sparkle feed of ${archive}: no disk image sits beside it, which pack--ditto writes where ASC_API_KEY_P8, ASC_API_KEY_ID, and ASC_API_ISSUER_ID are set`);
                }
                if (!Predicate.isTupleOf(held, 2)) {
                    return yield* Console.log(`Skipped the Sparkle feed of ${named}: ${missing.join(' and ')} not set`);
                }
                if (dryRun) {
                    return yield* Console.log(`Would publish the Sparkle feed of ${named} for ${tag} through generate_appcast and cf r2 objects put`);
                }
                const [key, bucket] = held;
                const [image] = images;
                const application = yield* spawn(['plutil', '-extract', 'ApplicationProperties.ApplicationPath', 'raw', '-n', '-o', '-', join(archive, 'Info.plist')], { cwd });
                const feed = new URL(yield* spawn(['plutil', '-extract', 'SUFeedURL', 'raw', '-n', '-o', '-', join(archive, 'Products', application, 'Contents', 'Info.plist')], { cwd }));
                const { assets } = yield* Effect.flatMap(spawn(['gh', 'release', 'view', tag, '--json', 'assets'], { cwd }), Schema.decodeEffect(Assets));
                const asset = yield* Effect.mapError(Effect.fromOption(Array.findFirst(assets, ({ name }) => name === image)), (cause) => new Cause.UnknownError(cause, `${tag} holds no ${image}`));
                const staging = yield* fs.makeTempDirectoryScoped();
                const appcast = join(staging, 'appcast.xml');
                yield* Effect.forEach(images, (name) => fs.copyFile(join(cwd, folder, name), join(staging, name)), { discard: true });
                yield* spawn(['generate_appcast', '--ed-key-file', '-', '--download-url-prefix', new URL('.', asset.url).href, '-o', appcast, ...words, staging], { cwd, stdin: Stream.encodeText(Stream.make(key)) });
                yield* spawn([fileURLToPath(new URL(cf.bin.cf, import.meta.resolve('cf/package.json'))), 'r2', 'objects', 'put', feed.pathname.slice(1), '--bucket-name', bucket, '--file', appcast, '--content-type', 'application/xml'], { cwd });
                return yield* Console.log(`Published the Sparkle feed of ${named} at ${feed.href}`);
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
