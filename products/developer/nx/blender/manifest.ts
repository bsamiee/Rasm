import { arch, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { quoteShellArg } from '@nx/devkit/internal';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, Path, Record, Schema } from 'effect';
import { Toml } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

class Manifest extends Schema.Class<Manifest, { readonly brand: unique symbol }>('Manifest')({
    id: Schema.NonEmptyString,
    version: Schema.NonEmptyString,
    type: Schema.optionalKey(Schema.Literals(['add-on', 'theme'])),
    platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey),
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

    // --- [PLATFORMS]

    static readonly #hosts: Record.ReadonlyRecord<string, string> = { darwin: 'macos', linux: 'linux', win32: 'windows' };

    get supported() {
        return this.build?.generated?.platforms ?? this.platforms;
    }

    get foreign() {
        return this.supported !== undefined && !this.supported.includes(`${Manifest.#hosts[platform] ?? platform}-${arch}`);
    }

    get nodePlatforms() {
        return Record.keys(Record.filter(Manifest.#hosts, (os) => this.supported?.some((entry) => entry.startsWith(`${os}-`)) ?? false));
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
