import { dirname, join } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Effect, FileSystem, Option, Schema, Struct } from 'effect';
import { hashMultiGlobWithWorkspaceContext, multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';

// --- [MODELS] --------------------------------------------------------------------------

const Strings = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Payload = <S extends Schema.Top>(value: S) => Schema.optionalKey(Schema.Struct({ value }).pipe(Schema.encodeKeys({ value: '_0' })));
const Setting = Schema.Struct({
    tool: Schema.String,
    condition: Schema.optionalKey(Schema.Struct({ config: Schema.optionalKey(Schema.String), platformNames: Strings })),
    kind: Schema.Struct({ define: Payload(Schema.String), headerSearchPath: Payload(Schema.String), linkedFramework: Payload(Schema.String), unsafeFlags: Payload(Strings) }),
});
const Dumped = Schema.Struct({
    ...Struct.Record(['cLanguageStandard', 'cxxLanguageStandard'], Schema.NonEmptyString.pipe(Schema.NullOr, Schema.optionalKey)),
    products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Record(Schema.String, Schema.Unknown) })),
    dependencies: Schema.Array(
        Schema.Struct({
            fileSystem: Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
        }),
    ),
    targets: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            path: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
            exclude: Strings,
            publicHeadersPath: Schema.optionalKey(Schema.String),
            settings: Schema.Array(Setting),
            dependencies: Schema.Array(Schema.Struct({ product: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])) })),
            pluginUsages: Schema.Struct({
                plugin: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])),
            }).pipe(Schema.Array, Schema.NullOr, Schema.withDecodingDefaultKey(Effect.succeed(null))),
        }),
    ),
}).pipe(Schema.fromJsonString);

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
        dumped: Dumped,
    }),
) {
    // --- [READING]

    static readonly scratch = Config.option(Config.NonEmptyString('CACHE_DIR')).pipe(
        Config.map(
            (cache) => (folder: string) =>
                Option.match(cache, {
                    onNone: () => join(folder, '.build'),
                    onSome: (root) => join(root, 'swiftpm', folder, '.build'),
                }),
        ),
    );

    static readonly products = (scratch: string, configuration: 'Debug' | 'Release') => join(scratch, 'out', 'Products', configuration);

    static readonly traited = (scratch: string, traits: readonly string[]) =>
        Array.match(traits, {
            onEmpty: () => ({ scratch, flags: Array.empty<string>() }),
            onNonEmpty: (enabled) => ({ scratch: `${scratch}-${enabled.join('-')}`, flags: ['--traits', enabled.join(',')] }),
        });

    static readonly toolchain = Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const [developer, swift, toolchains] = yield* Effect.all(
            [
                Effect.firstSuccessOf([Config.option(Config.NonEmptyString('DEVELOPER_DIR')).pipe(Effect.flatMap(Effect.fromOption)), fs.readLink('/var/db/xcode_select_link'), Effect.map(run(['xcode-select', '--print-path']), ({ stdout }) => stdout.trim())]).pipe(Effect.tap(fs.access), Effect.option),
                Effect.tryPromise({ try: () => which('swift', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate swift') }).pipe(Effect.map(Option.fromNullOr)),
                Config.option(Config.NonEmptyString('TOOLCHAINS')),
            ],
            { concurrency: 'unbounded' },
        );
        const installed = Option.match(Option.all([developer, swift]), { onNone: Array.empty<string>, onSome: ([dev, bin]) => [join(dev, '..', 'version.plist'), bin] });
        return { developer, installed, stamp: hashObject([...installed.map((at) => [at, hashFile(at)]), ['TOOLCHAINS', Option.getOrNull(toolchains)]]) };
    });

    static readonly open = Effect.fnUntraced(function* (workspaceRoot: string, manifests: readonly string[]) {
        const [{ developer, installed, stamp }, scratch, sources] = yield* Effect.all(
            [
                SwiftPackage.toolchain,
                SwiftPackage.scratch,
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
        const sourceHashes = new Map(Array.zip(manifests, sources));
        const stampOf = (file: string) => hashObject([sourceHashes.get(file) ?? '', stamp]);
        const cache = NxWorkspace.cache({ workspaceRoot, name: 'rasm-nx-swift-packages', schema: SwiftPackage });
        const dumps = NxWorkspace.cache({ workspaceRoot, name: 'rasm-nx-swift-manifests', schema: Schema.String });
        const invoke = (file: string, command: string, ...argv: readonly string[]) => Effect.map(run(['swift', command, '--package-path', dirname(file), '--scratch-path', scratch(dirname(file)), '--experimental-skip-acquiring-lock', ...argv], { cwd: workspaceRoot }), Struct.get('stdout'));
        const dump = (file: string) => dumps.read({ file }, stampOf(file), invoke(file, 'package', 'dump-package'));
        return {
            developer,
            installed,
            read: Effect.fnUntraced(function* (file: string) {
                const dumped = yield* dump(file);
                const { targets } = yield* Schema.decodeEffect(Dumped)(dumped);
                const folder = dirname(file);
                const roots = Array.dedupe(targets.flatMap(({ path }) => (path === undefined || path === null ? ['Sources', 'Source', 'src', 'srcs', 'Tests', 'Plugins'] : [path])));
                const listings = roots.map((at) => join(escapeGlob(join(folder, at)), '**/*'));
                const inventory = yield* Effect.tryPromise({
                    try: () => multiGlobWithWorkspaceContext(workspaceRoot, listings),
                    catch: (cause) => new Cause.UnknownError(cause, 'Failed to list Swift package members'),
                });
                const decoded = yield* cache.read(
                    { file },
                    hashObject([
                        stampOf(file),
                        Array.dedupe(inventory.flat())
                            .filter((entry) => !entry.endsWith('/Info.plist') && !entry.endsWith('.entitlements'))
                            .toSorted(),
                    ]),
                    Effect.map(invoke(file, 'package', 'describe', '--type', 'json'), (described) => ({ described, dumped })),
                );
                return { decoded, listings };
            }),
            dump,
        };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwiftPackage };
