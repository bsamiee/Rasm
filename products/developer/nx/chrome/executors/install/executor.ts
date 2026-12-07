import { dirname, join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Console, Effect, FileSystem, Schema } from 'effect';
import { DevTools } from '#/devtools';
import { Manifest } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const installExtension = executor(
    Schema.Struct({}).annotate({
        description: 'Installs an unpacked Chrome extension build into the running Chrome via chrome-devtools and reloads it',
    }),
    function* (_options, { files, project, root, targetName = 'install' }) {
        const fs = yield* FileSystem.FileSystem;
        const { candidates, source } = Array.match(yield* files, {
            onEmpty: () => ({ candidates: [join(root, project.data.root, Manifest.file)], source: 'its folder holds' }),
            onNonEmpty: (written) => ({ candidates: written.filter((file) => posix.basename(file) === Manifest.file).map((file) => join(root, file)), source: 'its builds wrote' }),
        });
        const folders = yield* Effect.filterMapEffect(candidates, (file) =>
            fs.readFileString(file).pipe(
                Effect.flatMap((text) => Manifest.decode(text, file)),
                Effect.as(dirname(file)),
                Effect.result,
            ),
        ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`${project.name}:${targetName} finds no ${Manifest.file} it takes in what ${source}`)));
        yield* Effect.forEach(
            folders,
            Effect.fnUntraced(function* (at) {
                const [folder] = yield* Effect.all([fs.realPath(at), DevTools.connect], { concurrency: 'unbounded' });
                yield* DevTools.invoke('install_extension', folder);
                const { extensions = [] } = yield* DevTools.invoke('list_extensions');
                const extension = yield* Effect.fromOption(
                    Array.findFirst(extensions, ({ path }) => path === folder),
                    () => new Cause.NoSuchElementError(`chrome-devtools list_extensions does not report ${folder}`),
                );
                const url = `chrome-extension://${extension.id}/${Manifest.file}`;
                const { extensionPages = [] } = yield* DevTools.invoke('new_page', url, '--background');
                const page = yield* Effect.fromOption(
                    Array.findFirst(extensionPages, (opened) => opened.url === url),
                    () => new Cause.NoSuchElementError(`chrome-devtools new_page ${url} opened no extension page`),
                );
                yield* DevTools.invoke('evaluate_script', '() => chrome.runtime.reload()', '--pageId', `${page.id}`, '--waitForStableDom', 'false');
                yield* Console.log(`installed: ${at} through chrome-devtools install_extension and chrome.runtime.reload()`);
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExtension };
