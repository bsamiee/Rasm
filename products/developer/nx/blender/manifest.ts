import { arch, platform } from 'node:process';
import { quoteShellArg } from '@nx/devkit/internal';
import { zip } from '@rasm/nx/zip';
import { Array, Effect, Option, Path, Record, Schema } from 'effect';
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
    static readonly store = 'https://extensions.blender.org';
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
        const hosts = Record.keys(Record.filter(Manifest.#hosts, (os) => this.supported?.some((entry) => entry.startsWith(`${os}-`)) ?? false));
        return Option.getOrUndefined(Option.liftPredicate(hosts.toSorted(), (sorted) => sorted.length > 0 && sorted.length < Record.size(Manifest.#hosts)));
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };
