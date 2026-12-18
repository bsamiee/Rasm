import { cp } from 'node:fs/promises';
import { basename, dirname, extname, join, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, PathFilter, Predicate, Record, Schema, UndefinedOr } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const YAK_ARCHIVES = PathFilter.select('[!.]*.yak');
const MANIFEST = 'manifest.yml';
const HOST_ASSEMBLIES: ReadonlySet<string> = new Set(['rhinocommon.dll', 'rhino.ui.dll', 'eto.dll', 'grasshopper2.dll', 'grasshopperio.dll']);
const DISALLOWED_EXTENSIONS: ReadonlySet<string> = new Set(['.pdb', '.xml']);
const WINDOWS_RUNTIME = /^lib\/runtimes\/win(?:-[^\/]+)?\//iv;
const GUID_KEYWORD = /^guid:[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iv;
const GRASSHOPPER_LIBRARY = /^(?:grasshopper(?:2|io)|rasm\.grasshopper)\//iv;
const GRASSHOPPER_DEPENDENCY = /^(?:grasshopper(?:2|io)|rasm\.grasshopper)$/iv;

// --- [MODELS] --------------------------------------------------------------------------

const decodeManifest = Schema.decodeUnknownEffect(Schema.Struct({ keywords: Schema.NullOr(Schema.Array(Schema.String)).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }));
const decodeDeps = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            targets: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Struct({ dependencies: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }))).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            libraries: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const packageName = (archive: string) => /^(?<name>[\w\-]+)-\d+\./v.exec(archive)?.groups?.['name']?.toLowerCase();

// --- [COMPOSITION] ---------------------------------------------------------------------

const packYak = executor(
    Schema.Struct({
        source: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Published project directory containing manifest.yml and plug-in outputs, relative to the workspace root; inferred from build outputs when omitted' }),
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative directory receiving the new Yak archives in place of earlier ones' }),
        platform: executor.defaulted(Schema.Literals(['mac', 'win', 'any']), 'any', 'Yak --platform target derived from MSBuild SupportedPlatform'),
        outputs: executor.outputs,
    }).annotate({ description: "Builds a Rhino Yak archive from the project's publish directory for its supported platforms" }),
    function* ({ source, outputPath, platform, __unparsed__ }, { files, project, root }) {
        const fs = yield* FileSystem.FileSystem;
        const published = yield* UndefinedOr.match(source, {
            onDefined: (dir) => Effect.succeed(resolve(root, dir)),
            onUndefined: () =>
                files.pipe(
                    Effect.map(Array.filter((file) => basename(file) === MANIFEST)),
                    Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: `${MANIFEST} in publish output` }, project.name)),
                    Effect.map(([manifest]) => dirname(resolve(root, manifest))),
                ),
        });
        const destination = resolve(root, outputPath);
        yield* fs.stat(join(published, MANIFEST)).pipe(
            Effect.filterOrFail(({ type }) => type === 'File'),
            Effect.mapError(() => new Cause.NoSuchElementError(`${published}: ${MANIFEST} missing in publish output`)),
        );
        const stage = yield* fs.makeTempDirectoryScoped();
        yield* Effect.tryPromise({ try: () => cp(published, stage, { recursive: true, dereference: true, filter: (at) => extname(at).toLowerCase() !== '.yak' }), catch: (cause) => new Cause.UnknownError(cause, `Failed to stage Yak package from ${published}`) });
        const staged = (yield* install.files(stage)).map((file) => file.replaceAll('\\', '/'));
        const { keywords } = yield* fs.readFileString(join(stage, MANIFEST)).pipe(
            Effect.flatMap((text) => Effect.fromResult(Yaml.parse(text))),
            Effect.flatMap(decodeManifest),
            Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [MANIFEST] }, project.name)),
        );
        const deps = yield* Effect.forEach(
            staged.filter((file) => {
                const lower = file.toLowerCase();
                return lower.startsWith('lib/') && lower.endsWith('.deps.json');
            }),
            (file) => fs.readFileString(join(stage, file)).pipe(Effect.flatMap(decodeDeps), Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, project.name))),
            { concurrency: 'unbounded' },
        );
        const manifestKeywords = keywords ?? [];
        const referencesGrasshopper =
            staged.some((file) => {
                const lower = file.toLowerCase();
                return lower === 'lib/rasm.grasshopper.dll' || lower.endsWith('.gha') || lower.endsWith('.ghicon');
            }) ||
            deps.some(
                ({ libraries, targets }) =>
                    Record.keys(libraries).some((key) => GRASSHOPPER_LIBRARY.test(key)) ||
                    Record.values(targets).some((entries) => Record.values(entries).some(({ dependencies }) => Record.keys(dependencies).some((key) => GRASSHOPPER_DEPENDENCY.test(key)))),
            );
        const findings = [
            ...staged.flatMap((file) => {
                const lower = file.toLowerCase();
                return [
                    ...(lower.startsWith('lib/') && HOST_ASSEMBLIES.has(basename(lower)) ? [`Host assembly packaged in publish output: ${file}`] : []),
                    ...(platform === 'mac' && WINDOWS_RUNTIME.test(file) ? [`Windows runtime asset packaged for mac target: ${file}`] : []),
                    ...(DISALLOWED_EXTENSIONS.has(extname(lower)) ? [`Disallowed publish artifact: ${file}`] : []),
                    ...(lower.endsWith('.resources.dll') && !lower.startsWith('lib/') ? [`Satellite assembly outside lib/: ${file}`] : []),
                ];
            }),
            ...(manifestKeywords.some((keyword) => GUID_KEYWORD.test(keyword)) ? [] : [`${MANIFEST} is missing a guid:<PlugInId> keyword`]),
            ...(referencesGrasshopper && !manifestKeywords.some((keyword) => keyword.toLowerCase() === 'grasshopper2') ? [`${MANIFEST} is missing the grasshopper2 keyword`] : []),
        ];
        yield* Array.match(findings, {
            onEmpty: () => Effect.void,
            onNonEmpty: (refused) => Effect.fail(NxError.of({ _tag: 'Refused', detail: `Invalid Yak publish directory ${published}`, findings: refused }, project.name)),
        });
        yield* run(['yak', 'build', '--platform', platform, ...__unparsed__], { cwd: stage });
        const [built] = yield* fs.glob(YAK_ARCHIVES, { root: stage }).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), () => new Cause.NoSuchElementError(`yak build must write one .yak archive from ${published}`)));
        const name = yield* Effect.fromNullishOr(packageName(built)).pipe(Effect.mapError(() => new Cause.IllegalArgumentError(`Invalid Yak archive filename: ${built}`)));
        const held = (yield* fs.glob(YAK_ARCHIVES, { root: destination })).filter((file) => packageName(file) === name);
        const output = held.includes(built) ? built : (held.find((file) => file.toLowerCase() === built.toLowerCase()) ?? built);
        yield* install([[join(stage, built), join(destination, output)], ...held.filter((file) => file !== output).map((file) => [undefined, join(destination, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packYak };
