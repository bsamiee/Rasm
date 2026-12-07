import { arch, platform } from 'node:process';
import { quoteShellArg } from '@nx/devkit/internal';
import { readZipEntry } from '@rasm/nx/zip';
import { Array, Cause, Effect, Path, Record, Schema } from 'effect';
import { Toml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

interface ParsedManifest {
    readonly id: string;
    readonly version: string;
    readonly platforms: readonly string[] | undefined;
    readonly supported: readonly string[] | undefined;
    readonly document: Record.ReadonlyRecord<string, unknown>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_FILE = 'blender_manifest.toml';
const DEFAULT_STORE = 'https://extensions.blender.org';
const PYTHON = ['run', '--no-project', 'python', '-c'] as const;
const BLENDER_EXT_PATH = "shutil.which('blender_ext.py', os.F_OK)";
const BUILDER_ARGS = [...PYTHON, `import os, runpy, shutil, sys; sys.argv[0] = ${BLENDER_EXT_PATH}; runpy.run_path(sys.argv[0], run_name='__main__')`] as const;
const RUNTIME_HASH_COMMAND = `uv ${PYTHON.join(' ')} ${quoteShellArg(`import hashlib, os, shutil; print(hashlib.file_digest(open(${BLENDER_EXT_PATH}, 'rb'), 'sha256').hexdigest())`)}`;

const BLENDER_OS: Partial<Record<NodeJS.Platform, string>> = {
    darwin: 'macos',
    linux: 'linux',
    win32: 'windows',
};

const NODE_OS: Record.ReadonlyRecord<string, 'darwin' | 'linux' | 'win32'> = {
    macos: 'darwin',
    linux: 'linux',
    windows: 'win32',
};

const UV_TARGETS: Record.ReadonlyRecord<string, string> = {
    'linux-x64': 'x86_64-manylinux_2_28',
    'macos-arm64': 'aarch64-apple-darwin',
    'macos-x64': 'x86_64-apple-darwin',
    'windows-x64': 'x86_64-pc-windows-msvc',
    'windows-arm64': 'aarch64-pc-windows-msvc',
};

// --- [MODELS] --------------------------------------------------------------------------

const Platforms = Schema.Array(Schema.String).pipe(Schema.optionalKey);

const ExtensionManifest = Schema.Struct({
    id: Schema.NonEmptyString,
    version: Schema.NonEmptyString,
    platforms: Platforms,
    build: Schema.Struct({
        generated: Schema.Struct({ platforms: Platforms }).pipe(Schema.optionalKey),
    }).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isForeign = (supported: readonly string[] | undefined, hostPlatform: NodeJS.Platform = platform, hostArch: string = arch): boolean => supported !== undefined && !supported.includes(`${BLENDER_OS[hostPlatform] ?? hostPlatform}-${hostArch}`);

const nodePlatforms = (supported: readonly string[] | undefined): readonly ('darwin' | 'linux' | 'win32')[] | undefined => {
    const mapped = supported === undefined ? [] : Array.dedupe(supported.flatMap((entry) => Array.fromNullishOr(NODE_OS[entry.split('-')[0] ?? '']))).toSorted();
    return mapped.length > 0 && mapped.length < Record.keys(NODE_OS).length ? mapped : undefined;
};

const parse = (text: string, file: string): Effect.Effect<ParsedManifest, Cause.UnknownError> =>
    Effect.fromResult(Toml.parse(text)).pipe(
        Effect.flatMap((document) =>
            Schema.decodeUnknownEffect(ExtensionManifest)(document).pipe(
                Effect.map(({ id, version, platforms, build }): ParsedManifest => ({
                    id,
                    version,
                    platforms,
                    supported: build?.generated?.platforms ?? platforms,
                    document,
                })),
            ),
        ),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)),
    );

const extract = (archivePath: string) => readZipEntry(archivePath, MANIFEST_FILE).pipe(Effect.flatMap((bytes) => parse(new TextDecoder().decode(bytes), `${archivePath}/${MANIFEST_FILE}`)));

const matchArchives = Effect.fnUntraced(function* (root: string, files: readonly string[], declared: Pick<ParsedManifest, 'id' | 'version'>, label: string) {
    const path = yield* Path.Path;
    const archives = files.filter((file) => file.endsWith('.zip') && !path.basename(file).startsWith('.'));
    const inspected = yield* Effect.forEach(
        archives,
        (file) => {
            const at = path.resolve(root, file);
            return extract(at).pipe(Effect.map((parsed) => ({ at, parsed })));
        },
        { concurrency: 'unbounded' },
    );
    const matching = inspected.filter(({ parsed }) => parsed.id === declared.id && parsed.version === declared.version && !isForeign(parsed.supported));
    return yield* Array.match(matching, {
        onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`${label} finds no ${MANIFEST_FILE} it takes in what its builds wrote`)),
        onNonEmpty: Effect.succeed,
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

type manifest = ParsedManifest;

const manifest = {
    file: MANIFEST_FILE,
    defaultStore: DEFAULT_STORE,
    builderArgs: BUILDER_ARGS,
    runtimeHashCommand: RUNTIME_HASH_COMMAND,
    uvTargets: UV_TARGETS,
    nodePlatforms,
    parse,
    extract,
    matchArchives,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { manifest };
