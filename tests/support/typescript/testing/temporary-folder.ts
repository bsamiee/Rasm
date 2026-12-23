import { Effect, FileSystem, Path, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const temporaryFolder = Effect.fnUntraced(function* (contents: Record.ReadonlyRecord<string, string | Uint8Array>) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    yield* Effect.forEach(
        Record.toEntries(contents),
        ([name, content]) => {
            const file = path.join(folder, name);
            return Effect.andThen(fs.makeDirectory(path.dirname(file), { recursive: true }), typeof content === 'string' ? fs.writeFileString(file, content) : fs.writeFile(file, content));
        },
        { discard: true },
    );
    return folder;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { temporaryFolder };
