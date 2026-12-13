import { arch, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { quoteShellArg } from '@nx/devkit/internal';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, Path, Record, Schema, SchemaGetter, Struct } from 'effect';
import { Toml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SYSTEMS = { darwin: { blender: 'macos', triple: 'apple-darwin' }, linux: { blender: 'linux', triple: 'unknown-linux-gnu' }, win32: { blender: 'windows', triple: 'pc-windows-msvc' } } as const;
const ARM64 = { blender: 'arm64', triple: 'aarch64' } as const;
const X64 = { blender: 'x64', triple: 'x86_64' } as const;
const MACHINES = { arm64: ARM64, aarch64: ARM64, x86_64: X64, AMD64: X64 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const System = Schema.Literals(Struct.keys(SYSTEMS));
const isSystem = Schema.is(System);
const target = (system: (typeof SYSTEMS)[keyof typeof SYSTEMS], machine: (typeof MACHINES)[keyof typeof MACHINES]) => ({ platform: `${system.blender}-${machine.blender}`, triple: `${machine.triple}-${system.triple}` });
const Target = Schema.TemplateLiteralParser([
    "platform_machine == '",
    Schema.Literals(Struct.keys(MACHINES)),
    "'",
    Schema.Literals([" and platform_python_implementation == 'CPython'", '']),
    " and sys_platform == '",
    System,
    "'",
]).pipe(
    Schema.decodeTo(Schema.Struct({ platform: Schema.NonEmptyString, triple: Schema.NonEmptyString }), {
        decode: SchemaGetter.transform(([, machine, , , , system]) => target(SYSTEMS[system], MACHINES[machine])),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Lock = Schema.Struct({
    'required-markers': Target.pipe(Schema.Array, Schema.optionalKey),
    options: Schema.optionalKey(Schema.Struct({ 'minimum-libc-version': Schema.optionalKey(Schema.Struct({ glibc: Schema.optionalKey(Schema.NonEmptyString) })) })),
    manifest: Schema.optionalKey(
        Schema.Struct({
            constraints: Schema.Struct({ name: Schema.NonEmptyString, specifier: Schema.String.check(Schema.isPattern(/^==[^\s;=*,]+$/u, { expected: 'exact version of a Blender-provided distribution' })) }).pipe(Schema.Array, Schema.optionalKey),
        }),
    ),
});

class Manifest extends Schema.Class<Manifest, { readonly brand: unique symbol }>('Manifest')({
    id: Schema.NonEmptyString,
    version: Schema.NonEmptyString,
    type: Schema.optionalKey(Schema.Literals(['add-on', 'asset-library', 'theme'])),
    platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    wheels: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    asset_library: Schema.optionalKey(
        Schema.Struct({
            remote_url: Schema.NonEmptyString,
            auth: Schema.optionalKey(Schema.Struct({ required: Schema.Boolean, auth_method: Schema.Literal('TOKEN') })),
        }),
    ),
    build: Schema.optionalKey(Schema.Struct({ generated: Schema.optionalKey(Schema.Struct({ platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey) })) })),
    document: Schema.Record(Schema.String, Schema.Unknown),
}) {
    // --- [BUILDER]

    static readonly file = 'blender_manifest.toml';
    static readonly store = Schema.URLFromString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('https://extensions.blender.org')));
    static readonly #python = ['run', '--no-project', 'python', '-c'];
    static readonly #builder = "shutil.which('blender_ext.py', os.F_OK)";
    static readonly builder = [...Manifest.#python, `import os, runpy, shutil, sys; sys.argv[0] = ${Manifest.#builder}; runpy.run_path(sys.argv[0], run_name='__main__')`];
    static readonly runtime = `uv ${Manifest.#python.join(' ')} ${quoteShellArg(`import hashlib, os, shutil; print(hashlib.file_digest(open(${Manifest.#builder}, 'rb'), 'sha256').hexdigest())`)}`;
    static readonly vendorScript = fileURLToPath(import.meta.resolve('#/executors/pack/vendored.py'));

    // --- [DECODING]

    static readonly parse = (text: string, file: string) =>
        Effect.fromResult(Toml.parse(text)).pipe(
            Effect.flatMap((document) => Schema.decodeUnknownEffect(Manifest)({ ...document, document })),
            Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)),
        );
    static readonly extract = (archive: string) => ZipArchive.read(archive, Manifest.file).pipe(Effect.flatMap((bytes) => Manifest.parse(new TextDecoder().decode(bytes), `${archive}/${Manifest.file}`)));
    static readonly lock = (text: string, file: string) => Effect.fromResult(Toml.parse(text)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Lock)), Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)));

    // --- [PLATFORMS]

    static readonly targets = Array.dedupeWith(Array.cartesianWith(Record.values(SYSTEMS), Record.values(MACHINES), target), (left, right) => left.platform === right.platform);
    static readonly hosts = (platforms: readonly string[]) => Struct.keys(SYSTEMS).filter((system) => platforms.some((entry) => entry.startsWith(`${SYSTEMS[system].blender}-`)));

    get supported() {
        return this.build?.generated?.platforms ?? this.platforms;
    }

    get foreign() {
        return this.supported !== undefined && !this.supported.includes(`${isSystem(platform) ? SYSTEMS[platform].blender : platform}-${arch}`);
    }

    locked(lock: typeof Lock.Type | undefined) {
        return lock?.['required-markers']?.map(Struct.get('platform')) ?? this.platforms;
    }

    // --- [ARCHIVES]

    archives(root: string, files: readonly string[], subject: string) {
        return Effect.flatMap(Path.Path, (path) =>
            Effect.filter(
                files.filter(ZipArchive.isFinished).map((file) => path.resolve(root, file)),
                (archive) => Effect.map(Manifest.extract(archive), (found) => found.id === this.id && found.version === this.version && !found.foreign),
                { concurrency: 'unbounded' },
            ),
        ).pipe(Effect.filterOrFail(Array.isArrayNonEmpty<string>, () => NxError.of({ _tag: 'Missing', expected: 'built platform archive' }, subject)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };
