import { dirname, join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Console, Effect, FileSystem, Schema } from 'effect';
import { DevTools } from '#/devtools';
import { Chrome } from '#/manifest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveUnpackedFolders = Effect.fnUntraced(function* (root: string, projectRoot: string, projectName: string, targetName: string, written: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const candidates = written.length > 0 ? written.filter((file) => !file.endsWith('.zip') && posix.basename(file) === Chrome.MANIFEST_FILE).map((file) => join(root, file)) : [join(root, projectRoot, Chrome.MANIFEST_FILE)];
    const folders = yield* Effect.filterMapEffect(candidates, (file) =>
        fs.readFileString(file).pipe(
            Effect.flatMap((text) => Chrome.decodeManifest(text, file)),
            Effect.as(dirname(file)),
            Effect.result,
        ),
    );
    return yield* Array.match(folders, {
        onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`${projectName}:${targetName} finds no ${Chrome.MANIFEST_FILE} it takes in what ${written.length > 0 ? 'its builds wrote' : 'its folder holds'}`)),
        onNonEmpty: Effect.succeed,
    });
});

const installUnpacked = Effect.fnUntraced(function* (at: string) {
    const fs = yield* FileSystem.FileSystem;
    const [folder] = yield* Effect.all([fs.realPath(at), DevTools.connect], { concurrency: 'unbounded' });
    yield* DevTools.call('install_extension', folder);
    const { extensions } = yield* DevTools.call('list_extensions');
    const extension = yield* Effect.fromOption(
        Array.findFirst(extensions ?? [], ({ path }) => path === folder),
        () => new Cause.NoSuchElementError(`chrome-devtools list_extensions does not report ${folder}`),
    );
    const url = `chrome-extension://${extension.id}/${Chrome.MANIFEST_FILE}`;
    const { extensionPages } = yield* DevTools.call('new_page', url, '--background');
    const page = yield* Effect.fromOption(
        Array.findFirst(extensionPages ?? [], (opened) => opened.url === url),
        () => new Cause.NoSuchElementError(`chrome-devtools new_page ${url} opened no extension page`),
    );
    yield* DevTools.call('evaluate_script', '() => chrome.runtime.reload()', '--pageId', `${page.id}`, '--waitForStableDom', 'false');
    yield* Console.log(`installed: ${at} through chrome-devtools install_extension and chrome.runtime.reload()`);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const installExtension = executor(
    Schema.Struct({}).annotate({
        description: 'Installs an unpacked Chrome extension build into the running Chrome via chrome-devtools and reloads it',
    }),
    function* (_options, { files, project, root, targetName = 'install' }) {
        const written = yield* files;
        const folders = yield* resolveUnpackedFolders(root, project.data.root, project.name, targetName, written);
        yield* Effect.forEach(folders, installUnpacked, { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExtension };
