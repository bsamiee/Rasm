import { hash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { delimiter, join } from 'node:path';
import process, { arch, platform } from 'node:process';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, identity, Option, Path, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const PYTHON = ['run', '--no-project', 'python', '-c'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

class Manifest extends Schema.Class<Manifest, { readonly brand: unique symbol }>('Manifest')({
    id: Schema.NonEmptyString,
    version: Schema.NonEmptyString,
    type: Schema.optionalKey(Schema.Literals(['add-on', 'asset-library', 'theme'])),
    platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    wheels: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    asset_library: Schema.optionalKey(Schema.Struct({ remote_url: Schema.NonEmptyString, auth: Schema.optionalKey(Schema.Struct({ required: Schema.Boolean, auth_method: Schema.Literal('TOKEN') })) })),
    build: Schema.optionalKey(Schema.Struct({ generated: Schema.optionalKey(Schema.Struct({ platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey) })) })),
    document: Schema.Record(Schema.String, Schema.Unknown),
}) {
    static readonly file = 'blender_manifest.toml';
    static readonly store = Schema.URLFromString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('https://extensions.blender.org')));
    static readonly builder = [...PYTHON, "import os, runpy, shutil, sys; sys.argv[0] = shutil.which('blender_ext.py', os.F_OK); runpy.run_path(sys.argv[0], run_name='__main__')"] as const;
    static readonly builderDigest = (): Option.Option<string> =>
        Array.findFirst((process.env['PATH'] ?? '').split(delimiter).filter(String.isNonEmpty), (dir) => Option.fromUndefinedOr(UndefinedOr.liftThrowable((at: string) => readFileSync(at))(join(dir, 'blender_ext.py'))).pipe(Option.map((bytes) => hash('sha256', bytes, 'hex'))));

    // --- [DECODING]

    static readonly platform = (target: string) => Option.map(Option.all([NxWorkspace.platform(target), NxWorkspace.architecture(target)]), ([system, architecture]) => `${{ darwin: 'macos', linux: 'linux', win32: 'windows' }[system]}-${architecture}`);
    static readonly Lock = Schema.Struct({
        'required-markers': Schema.String.check(Schema.makeFilter((marker: string) => Option.isSome(Manifest.platform(marker)) || 'an environment naming the sys_platform and platform_machine of one Blender platform')).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        options: Schema.optionalKey(Schema.Struct({ 'minimum-libc-version': Schema.optionalKey(Schema.Struct({ glibc: Schema.optionalKey(Schema.NonEmptyString) })) })),
        manifest: Schema.optionalKey(Schema.Struct({ constraints: Schema.Struct({ name: Schema.NonEmptyString, specifier: Schema.optionalKey(Schema.String), marker: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) })),
    });
    static readonly decoding = { parse: (text: string) => Result.map(Toml.parse(text), (document) => ({ ...document, document })) };

    // --- [ARCHIVES]

    locked(lock: typeof Manifest.Lock.Type | undefined) {
        const environments = Record.fromEntries((lock?.['required-markers'] ?? []).flatMap((marker) => Option.toArray(Manifest.platform(marker)).map((supported) => [supported, marker] as const)));
        return { environments, platforms: Array.match(Record.keys(environments), { onEmpty: () => this.platforms ?? [], onNonEmpty: identity }) };
    }

    supported() {
        return this.build?.generated?.platforms ?? this.platforms;
    }

    static readonly extract = (archive: string) =>
        run(['uv', '--color', 'never', ...PYTHON, 'import sys, zipfile\nwith zipfile.ZipFile(sys.argv[1]) as archive:\n    sys.stdout.buffer.write(archive.read(sys.argv[2]))', archive, Manifest.file]).pipe(
            Effect.mapBoth({ onFailure: (error) => NxError.of({ _tag: 'Refused', detail: error.message }, archive), onSuccess: Struct.get('stdout') }),
            Effect.flatMap(NxWorkspace.decode(Manifest, `${archive}/${Manifest.file}`, Manifest.decoding)),
        );

    archive(root: string, files: readonly string[], subject: string) {
        const host = Manifest.platform(`${platform}-${arch}`);
        return Effect.flatMap(Path.Path, (path) =>
            Effect.filter(
                files
                    .values()
                    .filter(ZipArchive.isFinished)
                    .map((file) => path.resolve(root, file)),
                (archive) => Effect.map(Manifest.extract(archive), (found) => found.id === this.id && found.version === this.version && (found.supported()?.some((supported) => Option.contains(host, supported)) ?? true)),
                { concurrency: 'unbounded' },
            ),
        ).pipe(
            Effect.filterOrFail(Array.isArrayNonEmpty<string>, () => NxError.of({ _tag: 'Missing', expected: 'built platform archive' }, subject)),
            Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of({ _tag: 'Ambiguous', candidates }, subject)),
            Effect.map(([only]) => only),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };
