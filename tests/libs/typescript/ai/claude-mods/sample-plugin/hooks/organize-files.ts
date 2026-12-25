import { Effect, FileSystem, Path, type PlatformError, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const refusal = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>) => Effect.map(Effect.flip(effect), ({ reason }) => reason._tag);

const organizeFiles = Effect.fnUntraced(function* (root: string, ranges: readonly { readonly offset?: number; readonly bytesToRead?: number }[]) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const at = (...names: readonly string[]) => path.join(root, ...names);
    yield* fs.makeDirectory(at('tree', 'branch', 'twig'), { recursive: true });
    yield* fs.makeDirectory(at('tree', 'branch'), { recursive: true });
    yield* fs.writeFileString(at('tree', 'branch', 'leaf'), 'blue');
    const refused = yield* Effect.all({ orphan: refusal(fs.makeDirectory(at('absent', 'twig'))), standing: refusal(fs.makeDirectory(at('tree'))), missing: refusal(fs.copy(at('absent'), at('copy'))) });
    yield* fs.copy(at('tree'), at('copy'));
    yield* fs.writeFileString(at('copy', 'branch', 'leaf'), 'red');
    yield* fs.copy(at('tree'), at('copy'));
    const kept = yield* fs.readFileString(at('copy', 'branch', 'leaf'));
    yield* fs.copy(at('tree'), at('copy'), { overwrite: true });
    const read = yield* Effect.forEach(ranges, (range) =>
        fs.stream(at('long'), range).pipe(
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
    return { refused, kept, read, temporary };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { organizeFiles };
