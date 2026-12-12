import { dirname, join, relative } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Effect, FileSystem, Option, Result, Schema, Struct } from 'effect';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';

// --- [MODELS] --------------------------------------------------------------------------

const Strings = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Payload = <S extends Schema.Top>(value: S) => Schema.optionalKey(Schema.Struct({ value }).pipe(Schema.encodeKeys({ value: '_0' })));
const Setting = Schema.Struct({
    tool: Schema.String,
    condition: Schema.optionalKey(Schema.Struct({ config: Schema.optionalKey(Schema.String), platformNames: Strings })),
    kind: Schema.Struct({ define: Payload(Schema.String), headerSearchPath: Payload(Schema.String), unsafeFlags: Payload(Strings) }),
});

class SwiftPackage extends Schema.Opaque<SwiftPackage>()(
    Schema.Struct({
        described: Schema.Struct({
            name: Schema.String,
            platforms: Schema.Array(Schema.Struct({ name: Schema.String, version: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            dependencies: Schema.Array(
                Schema.Struct({
                    url: Schema.optionalKey(Schema.String),
                    requirement: Schema.optionalKey(Schema.Struct({ range: Schema.Struct({ lower_bound: Schema.SemVerFromString, upper_bound: Schema.SemVerFromString }).pipe(Schema.Array, Schema.optionalKey) })),
                }),
            ),
            targets: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    type: Schema.String,
                    module_type: Schema.String,
                    path: Schema.String,
                    sources: Strings,
                    target_dependencies: Strings,
                    product_dependencies: Strings,
                    resources: Schema.Array(Schema.Struct({ path: Schema.String })).pipe(Schema.optionalKey),
                }),
            ),
            products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Record(Schema.String, Schema.Unknown) })),
        }).pipe(Schema.fromJsonString),
        dumped: Schema.Struct({
            ...Struct.Record(['cLanguageStandard', 'cxxLanguageStandard'], Schema.NonEmptyString.pipe(Schema.NullOr, Schema.optionalKey)),
            dependencies: Schema.Array(
                Schema.Struct({
                    fileSystem: Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
                }),
            ),
            targets: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    exclude: Strings,
                    publicHeadersPath: Schema.optionalKey(Schema.String),
                    settings: Schema.Array(Setting),
                    dependencies: Schema.Array(Schema.Struct({ product: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])) })),
                    pluginUsages: Schema.Struct({
                        plugin: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])),
                    }).pipe(Schema.Array, Schema.NullOr, Schema.withDecodingDefaultKey(Effect.succeed(null))),
                }),
            ),
        }).pipe(Schema.fromJsonString),
        debug: Schema.String,
        release: Schema.String,
    }),
) {
    // --- [READING]

    static readonly open = Effect.fnUntraced(function* (workspaceRoot: string, manifests: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const [developer, swift, toolchains, sources] = yield* Effect.all(
            [
                Effect.firstSuccessOf([Config.option(Config.NonEmptyString('DEVELOPER_DIR')).pipe(Effect.flatMap(Effect.fromOption)), fs.readLink('/var/db/xcode_select_link'), Effect.map(run(['xcode-select', '--print-path'], { cwd: workspaceRoot }), ({ stdout }) => stdout.trim())]).pipe(
                    Effect.tap(fs.access),
                    Effect.option,
                ),
                Effect.tryPromise({ try: () => which('swift', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate swift') }).pipe(Effect.map(Option.fromNullOr)),
                Config.option(Config.NonEmptyString('TOOLCHAINS')),
                Effect.tryPromise({
                    try: () =>
                        hashMultiGlobWithWorkspaceContext(
                            workspaceRoot,
                            manifests.map((file) => [escapeGlob(file), join(escapeGlob(dirname(file)), 'Package@swift-*.swift')]),
                        ),
                    catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Swift package manifests'),
                }),
            ],
            { concurrency: 'unbounded' },
        );
        const installed = Option.match(Option.all([developer, swift]), { onNone: Array.empty<string>, onSome: ([dev, bin]) => [join(dev, '..', 'version.plist'), bin] });
        const installedStamp = hashObject([...installed.map((at) => [at, hashFile(at)]), ['TOOLCHAINS', Option.getOrNull(toolchains)]]);
        const sourceHashes = new Map(Array.zip(manifests, sources));
        const stampOf = (file: string) => hashObject([sourceHashes.get(file) ?? '', installedStamp]);
        const cache = NxWorkspace.cache({ workspaceRoot, name: 'rasm-nx-swift-packages', schema: SwiftPackage });
        const invoke = (file: string, command: string, ...argv: readonly string[]) => Effect.map(run(['swift', command, '--package-path', dirname(file), '--experimental-skip-acquiring-lock', ...argv], { cwd: workspaceRoot }), Struct.get('stdout'));
        const dump = (file: string) => invoke(file, 'package', 'dump-package');
        const bin = (file: string, ...argv: readonly string[]) => Effect.map(invoke(file, 'build', ...argv, '--show-bin-path'), (at) => relative(workspaceRoot, at.trim()));
        return {
            developer,
            installed,
            read: (file: string) =>
                cache.read(
                    { file },
                    stampOf(file),
                    Effect.gen(function* () {
                        const { debug, ...texts } = yield* Effect.fromResult(Result.all(yield* Effect.all({ described: invoke(file, 'package', 'describe', '--type', 'json'), dumped: dump(file), debug: bin(file) }, { concurrency: 'unbounded', mode: 'result' })));
                        return { ...texts, debug, release: debug.endsWith('/debug') ? `${debug.slice(0, -'/debug'.length)}/release` : yield* bin(file, '--configuration', 'release') };
                    }),
                ),
            dump: (file: string) => Option.match(cache.find({ file }, stampOf(file)), { onNone: () => dump(file), onSome: ({ encoded }) => Effect.succeed(encoded.dumped) }),
        };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwiftPackage };
