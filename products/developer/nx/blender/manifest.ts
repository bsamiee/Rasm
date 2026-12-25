import { hash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { delimiter, join } from 'node:path';
import process, { arch, platform } from 'node:process';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, identity, Option, Path, Record, Result, Schema, String, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const UTF8 = new TextDecoder('utf-8', { fatal: true });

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
    static readonly extensionsPlatform = Schema.URLFromString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('https://extensions.blender.org')));
    static readonly extensionCommand = ['run', '--no-project', 'python', '-c', "import os, runpy, shutil, sys; sys.argv[0] = shutil.which('blender_ext.py', os.F_OK); runpy.run_path(sys.argv[0], run_name='__main__')"] as const;
    static readonly extensionCommandDigest = (): Option.Option<string> =>
        Array.findFirst((process.env['PATH'] ?? '').split(delimiter).filter(String.isNonEmpty), (dir) => Option.fromUndefinedOr(UndefinedOr.liftThrowable((at: string) => readFileSync(at))(join(dir, 'blender_ext.py'))).pipe(Option.map((bytes) => hash('sha256', bytes, 'hex'))));

    // --- [DECODING]

    static readonly platform = (target: string) => Option.map(Option.all([NxWorkspace.platform(target), NxWorkspace.architecture(target)]), ([system, architecture]) => `${{ darwin: 'macos', linux: 'linux', win32: 'windows' }[system]}-${architecture}`);
    static readonly Lock = Schema.Struct({
        'required-markers': NxWorkspace.listOf(Schema.String.check(Schema.makeFilter((marker: string) => Option.isSome(BlenderManifest.platform(marker)) || 'an environment naming the sys_platform and platform_machine of one Blender platform'))),
        options: Schema.optionalKey(Schema.Struct({ 'minimum-libc-version': Schema.optionalKey(Schema.Struct({ glibc: Schema.optionalKey(Schema.NonEmptyString) })) })),
        manifest: Schema.optionalKey(Schema.Struct({ constraints: Schema.Struct({ name: Schema.NonEmptyString, specifier: Schema.optionalKey(Schema.String), marker: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) })),
    });
    static readonly decoding = { parse: (text: string) => Result.map(Toml.parse(text), (document) => ({ ...document, document })) };

    // --- [ARCHIVES]

    locked(lock: typeof BlenderManifest.Lock.Type | undefined) {
        const environments = Record.fromEntries((lock?.['required-markers'] ?? []).flatMap((marker) => Option.toArray(BlenderManifest.platform(marker)).map((supported) => [supported, marker] as const)));
        return { environments, platforms: Array.match(Record.keys(environments), { onEmpty: () => this.platforms ?? [], onNonEmpty: identity }) };
    }

    supported() {
        return this.build?.generated?.platforms ?? this.platforms;
    }

    static readonly fromArchive = (archive: string) =>
        ZipArchive.read(archive, BlenderManifest.file).pipe(
            Effect.mapError((error) => NxError.of({ _tag: 'Refused', detail: error.message }, archive, error)),
            Effect.flatMap((bytes) => Effect.try({ try: () => UTF8.decode(bytes), catch: (cause) => NxError.of({ _tag: 'Refused', detail: Error.isError(cause) ? cause.message : globalThis.String(cause) }, archive, cause) })),
            Effect.flatMap(NxWorkspace.decode(BlenderManifest, `${archive}/${BlenderManifest.file}`, BlenderManifest.decoding)),
        );

    archive(root: string, files: readonly string[], subject: string) {
        const runningPlatform = BlenderManifest.platform(`${platform}-${arch}`);
        return Effect.flatMap(Path.Path, (path) =>
            Effect.filter(
                files
                    .values()
                    .filter(ZipArchive.isFinished)
                    .map((file) => path.resolve(root, file)),
                (findArchive) => Effect.map(BlenderManifest.fromArchive(findArchive), (found) => found.id === this.id && found.version === this.version && (found.supported()?.some((supported) => Option.contains(runningPlatform, supported)) ?? true)),
                { concurrency: 'unbounded' },
            ),
        ).pipe(Effect.flatMap((archives) => NxError.single(archives, 'built platform archive', subject)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { BlenderManifest };
