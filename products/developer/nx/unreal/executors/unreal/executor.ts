import { hash } from 'node:crypto';
import { constants, createReadStream, createWriteStream } from 'node:fs';
import { dirname, extname, join, parse, posix, resolve } from 'node:path';
import { env } from 'node:process';
import { pipeline } from 'node:stream/promises';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { escapeGlob, normalizePath, type ProjectGraph } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { install } from '@rasm/nx/install';
import { paths } from '@rasm/nx/paths';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, FileSystem, Order, Predicate, Record, Result, Schema } from 'effect';
import { Ini } from 'effect/encoding';
import { applyEdits, modify } from 'jsonc-parser';
import { engine } from '#/engine';

// --- [TYPES] ---------------------------------------------------------------------------

interface FabInput {
    readonly root: string;
    readonly descriptor: string;
    readonly text: string;
    readonly builds: string;
    readonly packages: Record.ReadonlyRecord<string, unknown>;
    readonly dependencies: readonly string[];
    readonly engines: readonly engine[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PERMISSION_MASK = constants.S_IRWXU | constants.S_IRWXG | constants.S_IRWXO;
const BUILD_DIR_LINE = /^-- Build files have been written to: (?<dir>.+)$/mu;

// --- [MODELS] --------------------------------------------------------------------------

const Report = Schema.fromJsonString(Schema.Struct({ tests: Schema.NonEmptyArray(Schema.Struct({ fullTestPath: Schema.String, state: Schema.String })) }));
const Platforms = Schema.String.pipe(Schema.Array, Schema.optionalKey);
class FabManifestData extends Schema.Opaque<FabManifestData>()(Schema.Struct({ FabURL: Schema.optionalKey(Schema.String), Modules: Schema.Array(Schema.Struct({ Name: Schema.String, PlatformAllowList: Platforms, PlatformDenyList: Platforms })) })) {}
const FabManifest = Schema.fromJsonString(FabManifestData);
const PluginPackages = Schema.fromJsonString(
    Schema.Struct({
        nx: Schema.Struct({ packages: Schema.Record(Schema.String, Schema.Struct({ project: Schema.String, target: Schema.optionalKey(Schema.String), configuration: Schema.optionalKey(Schema.String) })) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ packages: {} }))),
    }),
);
class Filter extends Schema.Opaque<Filter>()(Schema.Struct({ FilterPlugin: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) })) {}
const StringArray = Schema.Array(Schema.String);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readFiles = Effect.fnUntraced(function* (dir: string) {
    const fs = yield* FileSystem.FileSystem;
    return yield* Effect.filter(yield* fs.readDirectory(dir, { recursive: true }), (entry) => Effect.map(fs.stat(join(dir, entry)), ({ type }) => type === 'File'), { concurrency: 'unbounded' });
});

const listCrashesUnder = (at: string) => FileSystem.FileSystem.use((fs) => fs.glob('Crashes/*', { root: at })).pipe(Effect.map(Array.map((entry) => join(at, entry))));

const checkFabRules = ({ FabURL, Modules }: FabManifestData, dependencies: readonly string[], packages: readonly string[], code: readonly { readonly file: string; readonly text: string }[], archived: readonly string[], { FilterPlugin }: Filter) => {
    const segments = archived.map((file) => file.split('/'));
    const names = segments.filter(([, folder, nested]) => !(folder === 'Source' && nested === 'ThirdParty')).flat();
    return [
        ...(Modules.length > 0 ? [] : ['it declares no C++ module (Fab 4.3.6.1.c)']),
        ...Modules.filter(({ PlatformAllowList, PlatformDenyList }) => PlatformAllowList === undefined && PlatformDenyList === undefined).map(({ Name }) => `module ${Name} lists no platforms (Fab 4.3.6.b)`),
        ...(FabURL === undefined ? ['it states no FabURL (Fab 4.3.6.c)'] : []),
        ...dependencies.map((at) => `it depends on workspace plug-in ${at}, where Fab takes engine plug-ins alone (Fab 4.3.6.d)`),
        ...code.filter(({ text }) => !/^\/\/ Copyright (?!.*Epic Games)(?=.*\b\d{4}\b)/u.test(text)).map(({ file }) => `${file} opens with no // Copyright line naming its publisher and a year other than Epic Games (Fab 4.3.6.1.b)`),
        ...archived.filter((file) => /\.(?:exe|msi)$/iu.test(file)).map((file) => `${file} is an .exe or .msi (Fab 4.3.6.1.e)`),
        ...Array.dedupe(names.filter((segment) => !/^\w+(?:\.\w+)*$/u.test(segment))).map((segment) => `${segment} holds a character other than an English letter, digit, or underscore (Fab 4.3.7.1.c)`),
        ...archived.filter((file) => /^[^/]+\/(?:Binaries|Build|Intermediate|Saved)\//u.test(file)).map((file) => `${file} is build output (Fab 4.3.7.3.a)`),
        ...Array.dedupe(segments.flatMap((segment) => segment.slice(1, -1).slice(0, 1)))
            .filter((folder) => !(['Config', 'Content', 'Resources', 'Source'].includes(folder) || Record.has(FilterPlugin, `/${folder}/...`)))
            .map((folder) => `${folder} is no Config, Content, Resources, or Source folder and Config/FilterPlugin.ini lists no /${folder}/... (Fab 4.3.7.3.b)`),
        ...archived.filter(({ length }) => length > 170).map((file) => `${file} has path length ${file.length}, past 170 (Fab 4.3.7.3.c)`),
        ...packages.filter((folder) => !paths.isContained(posix.relative('Source/ThirdParty', folder))).map((folder) => `installed package folder ${folder} sits outside Source/ThirdParty/ (Fab 4.3.7.3.d)`),
    ];
};

const writeZip = Effect.fnUntraced(function* (entries: readonly (readonly [name: string, at: string])[], file: string) {
    const fs = yield* FileSystem.FileSystem;
    const sorted = Array.sortWith(entries, ([name]) => name, Order.String).filter(([name]) => extname(name) !== '.map');
    const members = yield* Effect.forEach(sorted, ([name, at]) => Effect.map(fs.stat(at), ({ type, mode }) => ({ name, at, type, mode: mode & PERMISSION_MASK })), { concurrency: 'unbounded' });
    const files = members.filter(({ type }) => type === 'File');
    yield* Effect.tryPromise({
        try: () => pipeline(createZipArchive(files.values().map(({ name, at, mode }) => ZipEntry.createStream(name, createReadStream(at), { mode }))), createWriteStream(file)),
        catch: (cause) => new Cause.UnknownError(cause, `${file} does not write`),
    });
});

const installNativePackage = Effect.fnUntraced(function* (root: string, projectRoot: string, preset: string, prefix: string, variables: Record.ReadonlyRecord<string, string>) {
    const fs = yield* FileSystem.FileSystem;
    const candidates = paths.ancestors(posix.join(paths.normalizeRoot(projectRoot), 'CMakePresets.json'));
    const tree = yield* Effect.fromOption(yield* Effect.findFirst(candidates, (dir) => fs.exists(join(root, dir, 'CMakePresets.json'))), () => new Cause.NoSuchElementError(`${projectRoot}: no enclosing CMakePresets.json found in workspace`));
    const treeCwd = join(root, tree);
    yield* fs.remove(prefix, { recursive: true, force: true });
    const configured = yield* run(['cmake', '--preset', preset], { cwd: treeCwd, env: variables });
    const binaryDir = yield* Effect.fromNullishOr(BUILD_DIR_LINE.exec(configured.stdout)?.groups?.['dir']?.trim()).pipe(Effect.mapError(() => new Cause.UnknownError(configured.stdout, `cmake --preset ${preset} printed no build directory`)));
    yield* run(['cmake', '--build', '--preset', preset], { cwd: treeCwd, env: variables, stdout: 'inherit', stderr: 'inherit' });
    const rel = posix.relative(tree, projectRoot);
    yield* run(['cmake', '--install', rel === '' || rel === '.' ? binaryDir : join(binaryDir, rel), '--prefix', prefix], { cwd: treeCwd, env: variables, stdout: 'inherit', stderr: 'inherit' });
    yield* fs.makeDirectory(prefix, { recursive: true });
    yield* fs.writeFileString(join(prefix, '.gitignore'), '*\n');
});

const evaluateFabArchiveEntries = Effect.fnUntraced(function* ({ root, descriptor, text, builds, packages, dependencies, engines }: FabInput) {
    const fs = yield* FileSystem.FileSystem;
    const { dir: folder, base, name } = parse(resolve(root, descriptor));
    const descriptorDir = posix.dirname(descriptor);
    const descriptorGlob = descriptorDir === '.' ? '**' : posix.join(escapeGlob(descriptorDir), '**');
    const sources = (yield* Effect.tryPromise({
        try: () => globWithWorkspaceContext(root, [descriptorGlob]),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to list files for ${descriptor}`),
    })).map((file) => posix.relative(descriptorDir, file));
    const code = yield* Effect.forEach(
        sources.filter((file) => /\.(?:c|cc|cpp|cxx|h|hh|hpp|hxx|inl|ipp|m|mm|cs)$/u.test(file)),
        (file) => Effect.map(fs.readFileString(join(folder, file)), (read) => ({ file: posix.join(descriptorDir, file), text: read })),
        { concurrency: 'unbounded' },
    );
    const manifest = yield* Effect.mapError(Schema.decodeEffect(FabManifest)(text), (cause) => new Cause.UnknownError(cause, `${descriptor} lists no Modules`));
    const rawFilter = sources.includes('Config/FilterPlugin.ini')
        ? yield* fs.readFileString(join(folder, 'Config', 'FilterPlugin.ini')).pipe(Effect.flatMap((content) => Effect.try({ try: () => Ini.parse(content), catch: (cause) => new Cause.UnknownError(cause, `${posix.join(descriptorDir, 'Config/FilterPlugin.ini')} does not parse`) })))
        : {};
    const filter = yield* Schema.decodeEffect(Filter)(rawFilter);
    const formatting = { formattingOptions: versionActions.detectJsonFormatting(text) };
    const packageDirs = Record.keys(packages).map(normalizePath);
    const place = (from: string, at = '') => Array.map((file: string) => [posix.join(name, normalizePath(at), normalizePath(file)), join(from, at, file)] as const);
    return yield* Effect.forEach(
        engines,
        Effect.fnUntraced(function* ({ version, platform }) {
            const [manifestFile, packaging] = [join(yield* fs.makeTempDirectoryScoped(), base), resolve(root, builds, version, name)];
            yield* fs.writeFileString(manifestFile, applyEdits(text, modify(text, ['EngineVersion'], `${version}.0`, formatting)));
            const libraries = yield* Effect.forEach(packageDirs, (at) => Effect.map(readFiles(join(packaging, at)), place(packaging, at)), { concurrency: 'unbounded' });
            const ignoreFiles = new Set(packageDirs.map((at) => posix.join(name, at, platform, '.gitignore')));
            const entries = new Map([...libraries.flat(), ...place(folder)(sources), [posix.join(name, base), manifestFile] as const].filter(([file]) => !ignoreFiles.has(file)));
            return { version, entries: [...entries], findings: checkFabRules(manifest, dependencies, packageDirs, code, [...entries.keys()], filter) };
        }),
    );
});

const installPluginPackages = Effect.fnUntraced(function* (root: string, descriptor: string, folder: string, projectGraph: ProjectGraph, packages: Record.ReadonlyRecord<string, { readonly project: string; readonly configuration?: string }>, current: engine) {
    const variables = { UNREAL_ENGINE_ROOT: current.root, CMAKE_SYSTEM_ENVIRONMENT_ID: hash('sha256', [env['CMAKE_SYSTEM_ENVIRONMENT_ID'] ?? '', current.identity].join('\n')) };
    yield* Effect.forEach(
        Record.toEntries(packages),
        Effect.fnUntraced(function* ([at, { project, configuration: preset = 'unreal' }]) {
            const node = yield* Effect.fromNullishOr(projectGraph.nodes[project]).pipe(Effect.mapError(() => new Cause.UnknownError(project, `${descriptor}: nx.packages references unknown project ${project}`)));
            yield* installNativePackage(root, node.data.root, preset, join(folder, at, current.platform), variables);
        }),
        { discard: true },
    );
});

const writeFabArchives = Effect.fnUntraced(function* (root: string, archivePath: string, name: string, evaluated: readonly { readonly version: string; readonly entries: readonly (readonly [string, string])[] }[]) {
    const fs = yield* FileSystem.FileSystem;
    const archiveDir = resolve(root, archivePath);
    yield* fs.remove(archiveDir, { recursive: true, force: true });
    yield* fs.makeDirectory(archiveDir, { recursive: true });
    yield* Effect.forEach(evaluated, ({ version, entries }) => writeZip(entries, resolve(archiveDir, `${name}-${version}.zip`)), { concurrency: 'unbounded', discard: true });
});

const installPluginToUsers = Effect.fnUntraced(function* (root: string, builds: string, name: string, users: readonly string[], editors: readonly engine[], skips: readonly { readonly at: string }[]) {
    const editorByProject = new Map(editors.map((each) => [each.project, each] as const));
    const skippedProjects = new Set(skips.map(({ at }) => resolve(root, at)));
    const pairs = yield* Effect.forEach(
        users.map((at) => resolve(root, at)).filter((target) => !skippedProjects.has(target)),
        (target) => {
            const known = editorByProject.get(target);
            return Effect.map(known === undefined ? engine(target) : Effect.succeed(known), ({ version, project }) => [resolve(root, builds, version, name), join(dirname(project), 'Plugins', name)] as const);
        },
    );
    yield* pairs.length > 0 ? install(pairs) : Effect.void;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const unreal = executor(
    Schema.Struct({
        descriptor: Schema.String.annotate({ description: '.uproject or .uplugin, relative to the workspace root as each other path' }),
        hosts: StringArray.annotate({ description: '.uproject files loading the descriptor, their engine associations naming its engines', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        dependencies: StringArray.annotate({ description: 'Plug-ins passed to BuildPlugin as -Dependencies', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        arguments: StringArray.annotate({ description: 'Build configuration, then UnrealBuildTool arguments, for the editor target of each host, none building no editor', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        databases: StringArray.annotate({ description: 'Plug-in folders relative to the .uproject, those outside it receiving a copy of its compile_commands.json, none writing no database', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        package: Schema.optionalKey(Schema.String).annotate({ description: 'Folder BuildPlugin writes a package per engine release into, after each nx.packages project installs via CMake with UNREAL_ENGINE_ROOT set, absent packaging nothing' }),
        report: Schema.optionalKey(Schema.String).annotate({ description: 'Folder receiving the automation report and editor log of each host, absent running no tests' }),
        checkFab: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Validates Fab store packaging rules without writing archives' }),
        archive: Schema.optionalKey(Schema.String).annotate({ description: 'Folder emptied, then receiving a Fab-validated source archive per engine, absent archiving nothing' }),
        builds: Schema.String.annotate({ description: 'Folder of BuildPlugin packages that checks, archives, and installs read', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
        users: StringArray.annotate({ description: '.uproject files enabling a plug-in from elsewhere, each receiving the package of its engine', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        engineIdentity: Schema.optionalKey(Schema.String).annotate({ description: 'Graph-stamped digest of engine Build.version and compiler identity for cache keying' }),
    }).annotate({ description: 'Runs Unreal Engine builds, clang database generation, static analysis, Fab checks, automation tests, packaging, and installation across each host engine' }),
    function* ({ descriptor, hosts, dependencies, arguments: configuration, databases, package: output, report, checkFab, archive, builds, users, __unparsed__: words }, { root, projectGraph }) {
        const fs = yield* FileSystem.FileSystem;
        const pluginPath = resolve(root, descriptor);
        const { dir: folder, name } = parse(pluginPath);
        const text = yield* fs.readFileString(pluginPath);
        const packages = descriptor.endsWith('.uplugin') ? (yield* Schema.decodeEffect(PluginPackages)(text)).nx.packages : {};
        const [editors, skips] = yield* Effect.partition(hosts, (at) => Effect.mapError(engine(resolve(root, at)), (error) => ({ at, error })));
        yield* Effect.forEach(skips, ({ at, error }) => (editors.length === 0 ? Effect.fail(error) : Console.log(`skipped ${at}: ${error.message}`)), { discard: true });
        const engines = Array.dedupeWith(editors, (one, other) => one.root === other.root);
        yield* configuration.length > 0
            ? Effect.forEach(
                  editors,
                  ({ project, scripts, platform }) =>
                      run([join(scripts, 'RunUBT.sh'), '-TargetType=Editor', platform, `-Project=${project}`, '-WaitMutex', '-NoHotReload', ...configuration, ...(databases.length > 0 ? [`-OutputDir=${folder}`] : []), ...(report === undefined ? words : [])], { cwd: root, stdout: 'inherit', stderr: 'inherit' }),
                  { discard: true },
              )
            : Effect.void;
        const beside = yield* Effect.filter(
            databases.filter(Predicate.not(paths.isContained)).map((at) => resolve(folder, at)),
            (at) => fs.exists(at),
            { concurrency: 'unbounded' },
        );
        yield* Effect.forEach(beside, (at) => fs.copyFile(join(folder, 'compile_commands.json'), join(at, 'compile_commands.json')), { discard: true });
        yield* output === undefined
            ? Effect.void
            : Effect.forEach(
                  engines,
                  Effect.fnUntraced(function* (current) {
                      yield* installPluginPackages(root, descriptor, folder, projectGraph, packages, current);
                      yield* run([join(current.scripts, 'RunUAT.sh'), 'BuildPlugin', `-Plugin=${pluginPath}`, `-Package=${resolve(root, output, current.version, name)}`, '-StrictIncludes', ...dependencies.map((at) => `-Dependencies=${resolve(root, at)}`), ...words], {
                          cwd: root,
                          stdout: 'inherit',
                          stderr: 'inherit',
                      });
                  }),
                  { discard: true },
              );
        yield* report === undefined
            ? Effect.void
            : Effect.forEach(
                  editors,
                  Effect.fnUntraced(function* ({ project, saved, binaries }) {
                      const host = parse(project).name;
                      const reportFolder = resolve(root, report, host);
                      const log = join(reportFolder, `${host}.log`);
                      const crashes = Effect.map(Effect.forEach([saved, join(dirname(project), 'Saved')], listCrashesUnder, { concurrency: 'unbounded' }), Array.flatten);
                      yield* fs.remove(reportFolder, { recursive: true, force: true });
                      const before = yield* crashes;
                      const execution = yield* Effect.result(run([join(binaries, 'UnrealEditor-Cmd'), project, `-ExecCmds=Automation RunTests ^${name}.;Quit`, '-nullrhi', '-unattended', '-nosplash', `-ReportExportPath=${reportFolder}`, `-abslog=${log}`, ...words], { cwd: root, stdout: 'inherit', stderr: 'inherit' }));
                      const crashFolders = Array.difference(yield* crashes, before);
                      const tests = yield* fs.readFileString(join(reportFolder, 'index.json')).pipe(Effect.flatMap(Schema.decodeEffect(Report)), Effect.result);
                      const unsuccessful = Result.match(tests, { onFailure: () => [], onSuccess: (index) => index.tests.filter(({ state }) => state !== 'Success') });
                      const failures = [
                          ...(unsuccessful.length > 0 ? [new Cause.UnknownError(unsuccessful, `${name} automation tests ended without success: ${unsuccessful.map(({ fullTestPath, state }) => [fullTestPath, state].join(' ')).join(', ')}`)] : []),
                          ...Array.getFailures([execution, Result.mapError(tests, (cause) => new Cause.UnknownError(cause, `${reportFolder} holds no automation test named ${name}`))]),
                      ];
                      yield* Array.match(failures, {
                          onEmpty: () => Effect.void,
                          onNonEmpty: (items) => Effect.fail(new Cause.UnknownError(items, [...items.map((failure) => failure.message), `${host} automation log: ${log}`, ...(crashFolders.length > 0 ? [`crash folders: ${crashFolders.join(', ')}`] : [])].join('\n'))),
                      });
                  }),
                  { discard: true },
              );
        yield* checkFab === true || archive !== undefined
            ? Effect.gen(function* () {
                  const evaluated = yield* evaluateFabArchiveEntries({ root, descriptor, text, builds, packages, dependencies, engines });
                  const violation = evaluated.find(({ findings }) => findings.length > 0);
                  yield* violation === undefined ? Effect.void : Effect.fail(new Cause.UnknownError(violation.findings, `${descriptor} fails Fab store checks:\n${violation.findings.join('\n')}`));
                  yield* archive === undefined ? Effect.void : writeFabArchives(root, archive, name, evaluated);
              })
            : Effect.void;
        yield* users.length > 0 ? installPluginToUsers(root, builds, name, users, editors, skips) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { unreal };
