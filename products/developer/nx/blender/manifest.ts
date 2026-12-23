import { hash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { delimiter, join, posix } from 'node:path';
import process, { arch, platform } from 'node:process';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Option, Path, Predicate, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const TARGETS = [
    { platform: 'linux-arm64', sys_platform: 'linux', platform_machine: 'aarch64' },
    { platform: 'linux-x64', sys_platform: 'linux', platform_machine: 'x86_64' },
    { platform: 'macos-arm64', sys_platform: 'darwin', platform_machine: 'arm64' },
    { platform: 'macos-x64', sys_platform: 'darwin', platform_machine: 'x86_64' },
    { platform: 'windows-arm64', sys_platform: 'win32', platform_machine: 'ARM64' },
    { platform: 'windows-x64', sys_platform: 'win32', platform_machine: 'AMD64' },
] as const;
const CLAUSES = /\b(?:platform_machine|sys_platform) == '[^']+'/gv;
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

    static readonly Lock = Schema.Struct({
        'required-markers': Schema.String.pipe(Schema.Array, Schema.optionalKey),
        options: Schema.optionalKey(Schema.Struct({ 'minimum-libc-version': Schema.optionalKey(Schema.Struct({ glibc: Schema.optionalKey(Schema.NonEmptyString) })) })),
        manifest: Schema.Struct({ members: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey), constraints: Schema.Struct({ name: Schema.NonEmptyString, specifier: Schema.optionalKey(Schema.String), marker: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) }).pipe(
            Schema.optionalKey,
        ),
        package: Schema.Struct({ name: Schema.NonEmptyString, source: Schema.optionalKey(Schema.Struct({ editable: Schema.optionalKey(Schema.String), virtual: Schema.optionalKey(Schema.String) })) }).pipe(Schema.Array, Schema.optionalKey),
    });
    static readonly members = (root: string, lock: typeof Manifest.Lock.Type) => {
        const names = new Set(lock.manifest?.members);
        return [root, ...(lock.package ?? []).flatMap(({ name, source }) => (names.has(name) ? Array.fromNullishOr(source?.editable ?? source?.virtual).map((at) => posix.join(root, at)) : []))];
    };
    static readonly decoding = { parse: (text: string) => Result.map(Toml.parse(text), (document) => ({ ...document, document })) };

    // --- [PLATFORMS]

    static readonly targets = (platforms: readonly string[] | undefined) => TARGETS.filter((target) => platforms?.includes(target.platform) ?? true);
    static readonly hosts = (platforms: readonly string[]) => Array.dedupe(Manifest.targets(platforms).map(Struct.get('sys_platform')));

    supported() {
        return this.build?.generated?.platforms ?? this.platforms;
    }

    foreign() {
        const supported = this.supported();
        return supported !== undefined && !Manifest.targets(supported).some((target) => target.sys_platform === platform && target.platform.endsWith(`-${arch}`));
    }

    locked(lock: typeof Manifest.Lock.Type | undefined) {
        const required = lock?.['required-markers']?.map((marker) => [...marker.matchAll(CLAUSES)].map(([clause]) => clause));
        return UndefinedOr.map(required, (markers) => TARGETS.filter(({ sys_platform: system, platform_machine: machine }) => markers.some((clauses) => Array.difference(clauses, [`sys_platform == '${system}'`, `platform_machine == '${machine}'`]).length === 0)).map(Struct.get('platform'))) ?? this.platforms;
    }

    // --- [ARCHIVES]

    static readonly extract = (archive: string) =>
        run(['uv', '--color', 'never', ...PYTHON, 'import sys, zipfile\nwith zipfile.ZipFile(sys.argv[1]) as archive:\n    sys.stdout.buffer.write(archive.read(sys.argv[2]))', archive, Manifest.file]).pipe(
            Effect.mapBoth({ onFailure: (error) => NxError.of({ _tag: 'Refused', detail: error.message }, archive), onSuccess: Struct.get('stdout') }),
            Effect.flatMap(NxWorkspace.decode(Manifest, `${archive}/${Manifest.file}`, Manifest.decoding)),
        );

    archive(root: string, files: readonly string[], subject: string) {
        return Effect.flatMap(Path.Path, (path) =>
            Effect.filter(
                files
                    .values()
                    .filter(ZipArchive.isFinished)
                    .map((file) => path.resolve(root, file)),
                (archive) => Effect.map(Manifest.extract(archive), (found) => found.id === this.id && found.version === this.version && !found.foreign()),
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
