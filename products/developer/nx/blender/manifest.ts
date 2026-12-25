import { hash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { delimiter, join, posix } from 'node:path';
import process, { arch, platform } from 'node:process';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, identity, Option, Path, Record, Result, Schema, String, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

class BlenderManifest extends Schema.Class<BlenderManifest, { readonly brand: unique symbol }>('BlenderManifest')({
    id: Schema.NonEmptyString,
    version: Schema.NonEmptyString,
    platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    wheels: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    build: Schema.optionalKey(Schema.Struct({ generated: Schema.optionalKey(Schema.Struct({ platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey) })) })),
    document: Schema.Record(Schema.String, Schema.Unknown),
}) {
    static readonly file = 'blender_manifest.toml';
    static readonly lockFile = 'uv.lock';
    static readonly extensionsPlatform = Schema.URLFromString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('https://extensions.blender.org')));
    static readonly extensionCommand = ['run', '--no-project', 'python', '-c', "import os, runpy, shutil, sys; sys.argv[0] = shutil.which('blender_ext.py', os.F_OK); runpy.run_path(sys.argv[0], run_name='__main__')"] as const;
    static readonly extensionCommandDigest = (): Option.Option<string> =>
        Array.findFirst((process.env['PATH'] ?? '').split(delimiter).filter(String.isNonEmpty), (dir) => Option.fromUndefinedOr(UndefinedOr.liftThrowable((file: string) => readFileSync(file))(join(dir, 'blender_ext.py'))).pipe(Option.map((bytes) => hash('sha256', bytes, 'hex'))));

    // --- [DECODING]

    static readonly platform = (target: string) => Option.map(Option.all([NxWorkspace.platform(target), NxWorkspace.architecture(target)]), ([system, architecture]) => `${{ darwin: 'macos', linux: 'linux', win32: 'windows' }[system]}-${architecture}`);
    static readonly runningPlatform = BlenderManifest.platform(`${platform}-${arch}`);
    static readonly Lock = Schema.Struct({
        'required-markers': NxWorkspace.listOf(Schema.String.check(Schema.makeFilter((marker: string) => Option.isSome(BlenderManifest.platform(marker)) || 'an environment naming the sys_platform and platform_machine of one Blender platform'))),
        options: Schema.optionalKey(Schema.Struct({ 'minimum-libc-version': Schema.optionalKey(Schema.Struct({ glibc: Schema.optionalKey(Schema.NonEmptyString) })) })),
        manifest: Schema.optionalKey(Schema.Struct({ constraints: Schema.Struct({ name: Schema.NonEmptyString, specifier: Schema.optionalKey(Schema.String), marker: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) })),
    });
    static readonly readLock = (root: string, workspace: string | undefined) => UndefinedOr.match(workspace, { onUndefined: () => Effect.undefined, onDefined: (folder) => NxWorkspace.decodeFile(BlenderManifest.Lock, posix.join(folder, BlenderManifest.lockFile), { root, parse: Toml.parse }) });
    static readonly decoding = { parse: (text: string) => Result.map(Toml.parse(text), (document) => ({ ...document, document })) };

    // --- [ARCHIVES]

    requiredPlatforms(lock: typeof BlenderManifest.Lock.Type | undefined) {
        const environments = Record.fromEntries((lock?.['required-markers'] ?? []).flatMap((marker) => Option.toArray(BlenderManifest.platform(marker)).map((required) => [required, marker] as const)));
        return { environments, platforms: Array.match(Record.keys(environments), { onEmpty: () => this.platforms ?? [], onNonEmpty: identity }) };
    }

    get supportedPlatforms() {
        return this.build?.generated?.platforms ?? this.platforms;
    }

    static readonly fromArchive = (archive: string) => ZipArchive.decode(BlenderManifest, archive, BlenderManifest.file, BlenderManifest.decoding).pipe(Effect.catchTag(['NoSuchElementError', 'UnknownError'], (error) => NxError.of({ _tag: 'Refused', detail: error.message }, archive, error)));

    findArchive(root: string, files: readonly string[], subject: string) {
        return Effect.flatMap(Path.Path, (path) =>
            Effect.filter(
                files
                    .values()
                    .filter(ZipArchive.isFinished)
                    .map((file) => path.resolve(root, file)),
                (file) => Effect.map(BlenderManifest.fromArchive(file), ({ id, version, supportedPlatforms }) => id === this.id && version === this.version && (supportedPlatforms?.some((supported) => Option.contains(BlenderManifest.runningPlatform, supported)) ?? true)),
                { concurrency: 'unbounded' },
            ),
        ).pipe(Effect.flatMap((archives) => NxError.single(archives, 'built platform archive', subject)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { BlenderManifest };
