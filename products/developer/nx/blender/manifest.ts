import { hash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { delimiter, join, posix } from 'node:path';
import process, { arch, platform } from 'node:process';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Option, Path, Predicate, Record, Result, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SYSTEMS = { darwin: { blender: 'macos', triple: 'apple-darwin' }, linux: { blender: 'linux', triple: 'unknown-linux-gnu' }, win32: { blender: 'windows', triple: 'pc-windows-msvc' } } as const;
const ARM64 = { blender: 'arm64', triple: 'aarch64' } as const;
const X64 = { blender: 'x64', triple: 'x86_64' } as const;
const MACHINES = { arm64: ARM64, aarch64: ARM64, x86_64: X64, AMD64: X64 } as const;
const PYTHON = ['run', '--no-project', 'python', '-c'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const System = Schema.Literals(Struct.keys(SYSTEMS));
const isSystem = Schema.is(System);
const target = (system: (typeof SYSTEMS)[keyof typeof SYSTEMS], machine: (typeof MACHINES)[keyof typeof MACHINES]) => ({ platform: `${system.blender}-${machine.blender}`, triple: `${machine.triple}-${system.triple}` });
const Target = Schema.TemplateLiteralParser(["platform_machine == '", Schema.Literals(Struct.keys(MACHINES)), Schema.Literals(["' and platform_python_implementation == 'CPython' and sys_platform == '", "' and sys_platform == '"]), System, "'"]).pipe(
    Schema.decodeTo(Schema.Struct({ platform: Schema.NonEmptyString, triple: Schema.NonEmptyString }), { decode: SchemaGetter.transform(([, machine, , system]) => target(SYSTEMS[system], MACHINES[machine])), encode: SchemaGetter.forbiddenEncoding }),
);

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
    // --- [BUILDER]

    static readonly file = 'blender_manifest.toml';
    static readonly store = Schema.URLFromString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('https://extensions.blender.org')));
    static readonly builder = [...PYTHON, "import os, runpy, shutil, sys; sys.argv[0] = shutil.which('blender_ext.py', os.F_OK); runpy.run_path(sys.argv[0], run_name='__main__')"] as const;
    static readonly builderDigest = (): Option.Option<string> =>
        Array.findFirst((process.env['PATH'] ?? '').split(delimiter).filter(String.isNonEmpty), (dir) => Option.fromUndefinedOr(UndefinedOr.liftThrowable((at: string) => readFileSync(at))(join(dir, 'blender_ext.py'))).pipe(Option.map((bytes) => hash('sha256', bytes, 'hex'))));

    // --- [DECODING]

    static readonly Lock = class Lock extends Schema.Opaque<Lock>()(
        Schema.Struct({
            'required-markers': Target.pipe(Schema.Array, Schema.optionalKey),
            options: Schema.optionalKey(Schema.Struct({ 'minimum-libc-version': Schema.optionalKey(Schema.Struct({ glibc: Schema.optionalKey(Schema.NonEmptyString) })) })),
            manifest: Schema.Struct({ members: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey), constraints: Schema.Struct({ name: Schema.NonEmptyString, specifier: Schema.optionalKey(Schema.String), marker: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) }).pipe(
                Schema.optionalKey,
            ),
            package: Schema.Struct({ name: Schema.NonEmptyString, source: Schema.optionalKey(Schema.Struct({ editable: Schema.optionalKey(Schema.String), virtual: Schema.optionalKey(Schema.String) })) }).pipe(Schema.Array, Schema.optionalKey),
        }),
    ) {};
    static readonly members = (root: string, lock: typeof Manifest.Lock.Type) => {
        const names = new Set(lock.manifest?.members);
        return [root, ...(lock.package ?? []).flatMap(({ name, source }) => (names.has(name) ? Array.fromNullishOr(source?.editable ?? source?.virtual).map((at) => posix.join(root, at)) : []))];
    };
    static readonly decoding = { parse: (text: string) => Result.map(Toml.parse(text), (document) => ({ ...document, document })) };
    static readonly extract = (archive: string) =>
        run(['uv', '--color', 'never', ...PYTHON, 'import sys, zipfile\nwith zipfile.ZipFile(sys.argv[1]) as archive:\n    sys.stdout.buffer.write(archive.read(sys.argv[2]))', archive, Manifest.file]).pipe(
            Effect.mapBoth({ onFailure: (error) => NxError.of({ _tag: 'Refused', detail: error.message }, archive), onSuccess: Struct.get('stdout') }),
            Effect.flatMap(NxWorkspace.decode(Manifest, `${archive}/${Manifest.file}`, Manifest.decoding)),
        );

    // --- [PLATFORMS]

    static readonly targets = Array.cartesianWith(Record.values(SYSTEMS), Array.dedupe(Record.values(MACHINES)), target);
    static readonly hosts = (platforms: readonly string[]) => Struct.keys(SYSTEMS).filter((system) => platforms.some((entry) => entry.startsWith(`${SYSTEMS[system].blender}-`)));

    supported() {
        return this.build?.generated?.platforms ?? this.platforms;
    }

    foreign() {
        return this.supported()?.includes(`${isSystem(platform) ? SYSTEMS[platform].blender : platform}-${arch}`) === false;
    }

    locked(lock: typeof Manifest.Lock.Type | undefined) {
        return lock?.['required-markers']?.map(Struct.get('platform')) ?? this.platforms;
    }

    // --- [ARCHIVES]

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
