import { executor } from '@rasm/nx/runtime';
import { Effect, FileSystem, Path, Schema } from 'effect';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        outputPath: Schema.String.annotate({ description: 'Folder, relative to the workspace root, receiving the package, each earlier package of the project in it removed first' }),
        nativeSdks: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({
            description: "Version header of each native SDK the package's native libraries can link, relative to the folder the environment variable keying it names, a .yak linking one taking that SDK's Rhino release as its distribution tag",
            default: {},
        }),
    }).annotate({
        title: 'Package',
        description: "Packs each host package the project's other builds wrote, else its tracked source folder: a .ccx zip for an Adobe UXP manifest.json, a .zip for a Chrome Manifest V3 manifest.json, a .zip for a Claude Code .claude-plugin/plugin.json, a .yak through yak build for a manifest.yml",
    }),
    function* (options, context) {
        const [fs, path, folders] = yield* Effect.all([FileSystem.FileSystem, Path.Path, find(context, ({ host, packed }) => (packed ? undefined : host.pack))]);
        const destination = path.join(context.root, options.outputPath);
        yield* fs.makeDirectory(destination, { recursive: true });
        const earlier = (yield* fs.glob(`*${folders[0][0].host.archive}`, { root: destination })).map((name) => path.join(destination, name));
        yield* Effect.forEach(earlier, (file) => fs.remove(file), { discard: true });
        yield* Effect.forEach(folders, ([found, pack]) => pack({ ...found, entries: found.entries.filter(([, at]) => !earlier.includes(at)) }, path.join(destination, `${found.name}${found.host.archive}`), options), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
