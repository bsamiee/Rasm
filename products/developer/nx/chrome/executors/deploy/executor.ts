import { join } from 'node:path';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { WebStoreDashboard } from '@rasm/web-extension/web-store/dashboard.node';
import { WebStoreItem } from '@rasm/web-extension/web-store/item';
import { Array, Cause, Console, Effect, FileSystem, Option, Record, Schema, Stream, String } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveUrls = Effect.fnUntraced(function* (cwd: string) {
    const privacy = String.trim((yield* runProcess(['gh', 'browse', '--no-browser', 'PRIVACY.md'], { cwd })).stdout);
    const homepage = new URL('.', privacy).href.replace(/\/$/v, '');
    const repository = privacy.split(/\/(?:blob|tree)\//v, 1)[0] ?? homepage;
    return { homepage, privacy, support: new URL('issues', `${repository}/`).href };
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const deploy = executor(
    Schema.Struct({ dryRun: executor.dryRun, outputsOf: Schema.String.annotate({ description: 'Target whose dependency outputs on disk the run reads in place of its own, so a preview runs no build' }).pipe(Schema.optionalKey) }).annotate({
        description: 'Brings the Chrome Web Store item of a packed extension to what store.json, PRIVACY.md, and store images state',
    }),
    function* ({ dryRun, outputsOf }, { files, outputs, project, root, targetName = 'deploy' }) {
        const fs = yield* FileSystem.FileSystem;
        const written = (yield* outputsOf === undefined ? files : outputs(outputsOf)).map((file) => join(root, file));
        const projectDir = join(root, project.data.root);
        const storeFile = join(projectDir, WebStoreItem.file);
        const { archive, manifest } = yield* Effect.findFirstFilter(written.filter(ZipArchive.isFinished), (file) =>
            ZipArchive.read(file, ExtensionManifest.file).pipe(
                Effect.flatMap((bytes) => NxWorkspace.decode(ExtensionManifest.Json, `${file}/${ExtensionManifest.file}`)(new TextDecoder().decode(bytes))),
                Effect.map((held) => ({ archive: file, manifest: held })),
                Effect.result,
            ),
        ).pipe(Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${project.name}:${targetName} finds no ${ExtensionManifest.file} it takes in what its builds wrote`))));
        const declared = yield* fs.readFileString(storeFile);
        const stated = yield* NxWorkspace.decode(WebStoreItem.Json, storeFile, WebStoreItem.decodeOptions)(declared);
        const iconPath = yield* Effect.fromOption(Record.get(manifest.icons, '128'), () => new Cause.NoSuchElementError(`${archive} names no 128 icon, the store icon`));
        const [urls, stage] = yield* Effect.all([resolveUrls(projectDir), fs.makeTempDirectoryScoped()], { concurrency: 'unbounded' });
        const icon = join(stage, 'store-icon.png');
        yield* Effect.all([Effect.flatMap(HttpClient.get(urls.privacy), HttpClientResponse.filterStatusOk), Effect.flatMap(ZipArchive.read(archive, iconPath), (bytes) => fs.writeFile(icon, bytes))], { concurrency: 'unbounded' });
        const dashboard = yield* WebStoreDashboard.open;
        yield* stated.itemId === undefined && dryRun ? Cause.done(`would create an item from ${archive} at ${dashboard.page.url}, write its ID to ${storeFile}, then set its listing and submit it for review`) : Effect.void;
        const itemId =
            stated.itemId ??
            (yield* dashboard.create(archive).pipe(
                Effect.tap((created) => fs.writeFileString(storeFile, NxWorkspace.editJson(declared, [[['itemId'], created]], { getInsertionIndex: () => 0 }))),
                Effect.tap((created) => Console.log(`created item ${created} from ${archive}, its ID written to ${storeFile}`)),
            ));
        const { status, changes } = yield* dashboard.compare(itemId, { ...urls, item: stated, images: [...written, icon] }).pipe(Effect.catchReason('ExtensionError', 'Refused', ({ detail = '' }, error) => NxError.from({ _tag: 'Refused', detail }, storeFile)(error)));
        yield* !Option.contains(status, 'Draft') && stated.itemId !== undefined && Array.isReadonlyArrayEmpty(changes) ? Cause.done(`${itemId} lists what ${storeFile} and the store images state, so nothing is submitted`) : Effect.void;
        yield* dryRun ? Cause.done([...changes.map(({ description }) => `would ${description}`), `would submit ${itemId} for review`].join('\n')) : Effect.void;
        yield* Stream.runForEach(dashboard.save(itemId, changes), (description) => Console.log(description));
        yield* Console.log(`submitted ${itemId} for review, ${Option.getOrElse(yield* dashboard.submit(), () => 'which states no status')}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { deploy };
