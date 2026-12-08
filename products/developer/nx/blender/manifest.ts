import { arch, platform } from 'node:process';
import { quoteShellArg } from '@nx/devkit/internal';
import { zip } from '@rasm/nx/zip';
import { Array, Effect, Path, Record, Schema } from 'effect';
import { Toml } from 'effect/encoding';
import { BlenderError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class Manifest extends Schema.Class<Manifest, { readonly brand: unique symbol }>('Manifest')({
    id: Schema.NonEmptyString,
    version: Schema.NonEmptyString,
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

    // --- [DECODING]

    static readonly parse = (text: string, file: string) =>
        Effect.fromResult(Toml.parse(text)).pipe(
            Effect.flatMap((document) => Schema.decodeUnknownEffect(Manifest)({ ...document, document })),
            Effect.mapError(BlenderError.of({ _tag: 'Undecodable' }, file)),
        );
    static readonly extract = (archive: string) => zip.read(archive, Manifest.file).pipe(Effect.flatMap((bytes) => Manifest.parse(new TextDecoder().decode(bytes), `${archive}/${Manifest.file}`)));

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
                files.filter((file) => file.endsWith('.zip') && !path.basename(file).startsWith('.')).map((file) => path.resolve(root, file)),
                (archive) => Effect.map(Manifest.extract(archive), (found) => found.id === this.id && found.version === this.version && !found.foreign),
                { concurrency: 'unbounded' },
            ),
        ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => BlenderError.of({ _tag: 'Unbuilt' }, subject)()));
    }
}

class Pyproject extends Schema.Class<Pyproject, { readonly brand: unique symbol }>('Pyproject')({
    project: Schema.optionalKey(Schema.Struct({ name: Schema.NonEmptyString })),
    'dependency-groups': Schema.optionalKey(Schema.Struct({ blender: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey) })),
}) {
    static readonly file = 'pyproject.toml';
    static readonly parse = (text: string, file: string) => Effect.fromResult(Toml.parse(text)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Pyproject)), Effect.mapError(BlenderError.of({ _tag: 'Undecodable' }, file)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest, Pyproject };
