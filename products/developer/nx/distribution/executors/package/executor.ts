import { executor } from '@rasm/nx/runtime';
import { Effect, FileSystem, Path, Schema } from 'effect';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        outputPath: Schema.String.annotate({ description: 'Folder receiving the package, relative to the workspace root, every archive of that host in it removed first' }),
        nativeSdks: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({ description: 'Version headers keyed by the variable naming their SDK folder, a .yak linking that SDK taking its Rhino release as distribution tag', default: {} }),
    }).annotate({ description: 'Packs host packages other builds of the project wrote, else its tracked sources' }),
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
