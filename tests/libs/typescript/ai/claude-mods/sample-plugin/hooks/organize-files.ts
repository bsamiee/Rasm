import { Effect, FileSystem, Path, type PlatformError, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const refusal = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>) => Effect.map(Effect.flip(effect), ({ reason }) => reason._tag);

const organizeFiles = Effect.fnUntraced(function* (root: string, ranges: readonly { readonly offset?: number; readonly bytesToRead?: number }[]) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const inRoot = (...names: readonly string[]) => path.join(root, ...names);
    yield* fs.makeDirectory(inRoot('tree', 'branch', 'twig'), { recursive: true });
    yield* fs.makeDirectory(inRoot('tree', 'branch'), { recursive: true });
    yield* fs.writeFileString(inRoot('tree', 'branch', 'leaf'), 'blue');
    const refusals = yield* Effect.all({ orphan: refusal(fs.makeDirectory(inRoot('absent', 'twig'))), standing: refusal(fs.makeDirectory(inRoot('tree'))), missing: refusal(fs.copy(inRoot('absent'), inRoot('copy'))) });
    yield* fs.copy(inRoot('tree'), inRoot('copy'));
    yield* fs.writeFileString(inRoot('copy', 'branch', 'leaf'), 'red');
    yield* fs.copy(inRoot('tree'), inRoot('copy'));
    const leaf = yield* fs.readFileString(inRoot('copy', 'branch', 'leaf'));
    yield* fs.copy(inRoot('tree'), inRoot('copy'), { overwrite: true });
    const slices = yield* Effect.forEach(ranges, (range) =>
        fs.stream(inRoot('long'), range).pipe(
            Stream.mkUint8Array,
            Effect.map((bytes) => [bytes.length, ...bytes.subarray(0, 3), ...bytes.subarray(-3)]),
        ),
    );
    const temporary = yield* Effect.gen(function* () {
        const folder = yield* fs.makeTempDirectoryScoped({ directory: root, prefix: 'shade-' });
        const file = yield* fs.makeTempFileScoped({ directory: root, suffix: '.txt' });
        yield* fs.writeFileString(path.join(folder, 'note'), 'blue');
        return { isNamed: path.basename(folder).startsWith('shade-') && file.endsWith('.txt'), note: yield* fs.readFileString(path.join(folder, 'note')), text: yield* fs.readFileString(file) };
    }).pipe(Effect.scoped);
    return { refusals, leaf, slices, temporary };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { organizeFiles };
