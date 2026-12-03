import { executor, Folder, Words } from '@rasm/nx/runtime';
import { Effect, FileSystem, Path, Schema } from 'effect';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        outputPath: Schema.String.annotate({ description: 'Folder, relative to the workspace root, receiving the package, each earlier package of the project in it removed first' }),
        nativeSdks: Schema.Array(Folder).pipe(Schema.optionalKey).annotate({ description: "Version header of each native SDK the package's native libraries can link, a .yak linking one taking that SDK's Rhino release as its distribution tag", default: [] }),
        __unparsed__: Words,
    }).annotate({
        title: 'Package',
        description: "Packs each host package the project's other builds wrote, else its tracked source folder: a .ccx zip for an Adobe UXP manifest.json, a .zip for a Chrome Manifest V3 manifest.json, a .zip for a Claude Code .claude-plugin/plugin.json, a .yak through yak build for a manifest.yml",
    }),
    function* (stated, context) {
        const [fs, path, folders] = yield* Effect.all([FileSystem.FileSystem, Path.Path, find(context, ({ host, packed }) => (packed ? undefined : host.build?.pack))]);
        const destination = path.join(context.root, stated.outputPath);
        yield* fs.makeDirectory(destination, { recursive: true });
        const held = (yield* fs.readDirectory(destination)).map((name) => path.join(destination, name));
        yield* Effect.forEach(
            folders,
            Effect.fnUntraced(function* ([found, pack]) {
                const earlier = held.filter((file) => file.endsWith(found.host.archive));
                yield* Effect.forEach(earlier, (file) => fs.remove(file), { discard: true });
                yield* pack({ ...found, names: found.names.filter((name) => !earlier.includes(path.join(found.at, name))), tags: context.project.data.tags ?? [] }, path.join(destination, `${found.name}${found.host.archive}`), stated);
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
