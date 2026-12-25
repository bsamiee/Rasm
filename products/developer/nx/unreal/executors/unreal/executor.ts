import { dirname, extname, join, parse, posix, resolve } from 'node:path';
import { escapeGlob, type ProjectGraphProjectNode } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { UnrealDescriptor } from '#/descriptor';
import { UnrealEngine } from '#/engine';

// --- [VALUES] --------------------------------------------------------------------------

const BUILD_FOLDERS = new Set(['Binaries', 'Build', 'DerivedDataCache', 'Intermediate', 'Saved']);
const FAB_FOLDERS = new Set(['Config', 'Content', 'Resources', 'Source']);

// --- [TYPES] ---------------------------------------------------------------------------

const Report = UnrealDescriptor.fromJson(Schema.Struct({ tests: Schema.NonEmptyArray(Schema.Struct({ fullTestPath: Schema.String, state: Schema.String })) }));
const decodeFilter = Schema.decodeEffect(Schema.Struct({ FilterPlugin: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }));
const Strings = Schema.Array(Schema.String);
const Prefix = Schema.Struct(Struct.Record(['tree', 'configuration', 'folder'], Schema.String));
const Options = Schema.Struct({
    descriptor: Schema.optionalKey(Schema.String).annotate({ description: '.uproject or .uplugin, relative to the workspace root as each other path, absent when installing a CMake prefix alone' }),
    projects: Strings.check(Schema.isMinLength(1)).annotate({ description: '.uproject files loading the descriptor, their engine associations naming its engines' }),
    dependencies: executor.withDefault(Strings, [], 'Plug-ins passed to BuildPlugin as -Dependencies'),
    buildArguments: executor.withDefault(Strings, [], 'Build configuration, then UnrealBuildTool arguments, for the editor target of each project, none building no editor'),
    compilationDatabaseFolders: executor.withDefault(Strings, [], 'Plug-in folders relative to the .uproject, those outside it receiving a copy of its compile_commands.json, none writing no database'),
    prefix: Schema.optionalKey(Prefix).annotate({ description: 'CMake tree and preset the project installs from for the engine of the projects, and the folder receiving a prefix per engine release, absent installing none' }),
    prefixes: executor.withDefault(Schema.Record(Schema.String, Schema.String), {}, 'Folders of plug-in sources, each receiving under its host platform the prefix installed for the engine in its value before a compile'),
    package: Schema.optionalKey(Schema.Struct(Struct.Record(['folder', 'log'], Schema.String))).annotate({ description: 'Folder BuildPlugin writes a package per engine release into, and the folder receiving the AutomationTool logs of each release, absent packaging nothing' }),
    report: Schema.optionalKey(Schema.String).annotate({ description: 'Folder receiving the automation report and editor log of each project, absent running no tests' }),
    checkFab: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Validates Fab store packaging rules without writing archives' }),
    archive: Schema.optionalKey(Schema.String).annotate({ description: 'Folder emptied, then receiving a Fab-validated source archive per engine, absent archiving nothing' }),
    packageFolder: executor.withDefault(Schema.String, '.', 'Folder of BuildPlugin packages that checks, archives, and installs read'),
    enablingProjects: executor.withDefault(Strings, [], 'Projects enabling a plug-in from elsewhere, each receiving the package of its engine'),
    engineDigest: Schema.optionalKey(Schema.String).annotate({ description: 'Graph-stamped digest of engine Build.version and compiler identity for cache keying' }),
}).annotate({ description: 'Installs CMake prefixes of native packages and runs Unreal Engine builds, clang database generation, static analysis, Fab checks, automation tests, packaging, and installation across the engine of each project' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveEditors = Effect.fnUntraced(function* (root: string, projects: readonly string[]) {
    const [editors, skips] = yield* Effect.partition(projects, (project) => Effect.mapError(UnrealEngine.find(resolve(root, project)), (error) => ({ project, error })));
    yield* editors.length === 0 && Array.isReadonlyArrayNonEmpty(skips) ? Effect.fail(skips[0].error) : Effect.forEach(skips, ({ project, error }) => Console.log(`skipped ${project}: ${error.message}`), { discard: true });
    const engines = Array.dedupeWith(editors, (one, other) => one.root === other.root);
    const ambiguous = Record.toEntries(Array.groupBy(engines, Struct.get('version'))).find(([, group]) => group.length > 1);
    yield* ambiguous === undefined ? Effect.void : Effect.fail(NxError.of({ _tag: 'Ambiguous', candidates: Array.map(ambiguous[1], Struct.get('root')) }, ambiguous[0]));
    return { editors, engines };
});

const installPrefix = Effect.fnUntraced(function* (root: string, project: ProjectGraphProjectNode, { tree, configuration, folder }: typeof Prefix.Type, engine: UnrealEngine) {
    const [fs, { CMakeTree }] = yield* Effect.all([FileSystem.FileSystem, Effect.promise(() => import('@rasm/nx-cpp/cmake-tree'))]);
    const { prefix, staged } = yield* new CMakeTree({ workspaceRoot: root, tree, environment: { UNREAL_ENGINE_ROOT: engine.root } }).stage(project, { configure: configuration, build: ['--preset', configuration] }, ['--prefix', resolve(root, folder, engine.version)]);
    yield* fs.writeFileString(join(staged, '.gitignore'), '*\n');
    yield* install([[staged, prefix]]);
}, Effect.scoped);

const stagePrefixes = (root: string, prefixes: Record.ReadonlyRecord<string, string>, { version, host }: UnrealEngine) => install(Record.collect(prefixes, (destination, prefix) => [resolve(root, prefix, version), resolve(root, destination, host.name)] as const));

const runAutomation = Effect.fnUntraced(function* (root: string, name: string, folder: string, editors: readonly UnrealEngine[], extra: readonly string[], shell: { readonly cwd: string; readonly stdout: 'inherit'; readonly stderr: 'inherit' }) {
    const fs = yield* FileSystem.FileSystem;
    yield* Effect.validate(
        editors,
        Effect.fnUntraced(function* (editor) {
            const host = parse(editor.project).name;
            const reports = resolve(root, folder, host);
            const log = join(reports, `${host}.log`);
            const savedFolders = yield* editor.saved;
            const crashes = Effect.map(
                Effect.forEach([savedFolders, join(dirname(editor.project), 'Saved')], (savedFolder) => Effect.map(NxWorkspace.listOptional(join(savedFolder, 'Crashes')), (entries) => entries.map((entry) => join(savedFolder, 'Crashes', entry))), { concurrency: 'unbounded' }),
                Array.flatten,
            );
            yield* fs.remove(reports, { recursive: true, force: true });
            const before = yield* crashes;
            const execution = yield* Effect.result(runProcess([join(editor.root, 'Engine', 'Binaries', editor.host.name, 'UnrealEditor-Cmd'), editor.project, `-ExecCmds=Automation RunTests ^${name}.;Quit`, '-nullrhi', '-unattended', '-nosplash', `-ReportExportPath=${reports}`, `-abslog=${log}`, ...extra], shell));
            const index = yield* NxWorkspace.decodeFile(Report, join(reports, 'index.json')).pipe(Effect.result);
            const failing = Result.match(index, { onFailure: () => [], onSuccess: ({ tests }) => tests.filter(({ state }) => state !== 'Success').map(({ fullTestPath, state }) => `${fullTestPath} ${state}`) });
            const after = yield* crashes;
            yield* Array.isReadonlyArrayNonEmpty(failing) || Result.isFailure(execution) || Result.isFailure(index)
                ? Effect.fail(NxError.of({ _tag: 'Refused', detail: `automation failed (${log})`, ...(Array.isReadonlyArrayNonEmpty(failing) && { findings: failing }) }, host, [...Array.getFailures([execution, index]), ...Array.difference(after, before)]))
                : Effect.void;
        }),
        { discard: true },
    );
});

const packageFab = Effect.fnUntraced(function* (root: string, descriptor: string, plugin: string, { dependencies, packageFolder, archive }: typeof Options.Type, engines: readonly UnrealEngine[]) {
    const fs = yield* FileSystem.FileSystem;
    const { dir, base, name } = parse(plugin);
    const text = yield* fs.readFileString(plugin);
    const manifest = yield* NxWorkspace.decode(UnrealDescriptor.Json, descriptor)(text);
    const pluginFolder = posix.dirname(descriptor);
    const sources = (yield* Effect.tryPromise({ try: () => globWithWorkspaceContext(root, [posix.join(escapeGlob(pluginFolder), '**')]), catch: NxError.from({ _tag: 'Unavailable' }, descriptor) })).map((file) => posix.relative(pluginFolder, file));
    const unattributedFiles = yield* Effect.filter(
        sources.filter((file) => /\.(?:[ch](?:pp|xx)?|cc|cs|hh|i(?:nl|pp)|mm?)$/v.test(file)),
        (file) => Effect.map(fs.readFileString(join(dir, file)), (content) => !/^\/\/ Copyright (?!.*Epic Games)(?=.*\b\d{4}\b)/v.test(UnrealDescriptor.stripBom(content))),
        { concurrency: 'unbounded' },
    );
    const { FilterPlugin } = yield* decodeFilter(sources.includes('Config/FilterPlugin.ini') ? UnrealDescriptor.parseIni(yield* fs.readFileString(join(dir, 'Config', 'FilterPlugin.ini'))) : {});
    const folders = Record.keys(manifest.nx.packages);
    const ignoredFiles = new Set(folders.flatMap((folder) => Record.values(UnrealEngine.hosts).map((host) => posix.join(name, folder, host.name, '.gitignore'))));
    const place = (from: string, folder = '') => Array.map((file: string) => [posix.join(name, folder, file), join(from, folder, file)] as const);
    const keepEntry = ([file]: readonly [string, string]) => !ignoredFiles.has(file) && extname(file) !== '.map';
    const checkPaths = (archivedFiles: readonly string[]) => {
        const segments = archivedFiles.map((file) => file.split('/'));
        return [
            ...archivedFiles.flatMap((file) => (/\.(?:exe|msi)$/iv.test(file) ? [`${file} is an .exe or .msi (Fab 4.3.6.1.e)`] : [])),
            ...Array.dedupe(segments.flatMap((parts) => (parts[1] === 'Source' && parts[2] === 'ThirdParty' ? [] : parts))).flatMap((segment) => (/^\w+(?:\.\w+)*$/v.test(segment) ? [] : [`${segment} holds a character other than an English letter, digit, or underscore (Fab 4.3.7.1.c)`])),
            ...archivedFiles.flatMap((file, index) => (BUILD_FOLDERS.has(segments[index]?.[1] ?? '') ? [`${file} is build output (Fab 4.3.7.3.a)`] : [])),
            ...Array.dedupe(segments.flatMap((parts) => (parts.length > 2 ? parts.slice(1, 2) : []))).flatMap((folder) =>
                FAB_FOLDERS.has(folder) || BUILD_FOLDERS.has(folder) || Record.has(FilterPlugin, `/${folder}/...`) ? [] : [`${folder} is no Config, Content, Resources, or Source folder and Config/FilterPlugin.ini lists no /${folder}/... (Fab 4.3.7.3.b)`],
            ),
            ...archivedFiles.flatMap((file) => (file.length > 170 ? [`${file} has path length ${file.length}, past 170 (Fab 4.3.7.3.c)`] : [])),
        ];
    };
    const baseEntries = place(dir)(sources).filter(keepEntry);
    const baseKeys = new Set(baseEntries.map(([file]) => file));
    const descriptorFindings = [
        ...(manifest.Modules.length > 0 ? [] : ['it declares no C++ module (Fab 4.3.6.1.c)']),
        ...manifest.Modules.flatMap(({ Name, PlatformAllowList, PlatformDenyList }) => ((PlatformAllowList?.length ?? 0) === 0 && (PlatformDenyList?.length ?? 0) === 0 ? [`module ${Name} lists no platforms (Fab 4.3.6.b)`] : [])),
        ...(String.isNonEmpty(manifest.FabURL?.trim() ?? '') ? [] : ['it states no FabURL (Fab 4.3.6.c)']),
        ...dependencies.map((dependency) => `it depends on workspace plug-in ${dependency}, where Fab takes engine plug-ins only (Fab 4.3.6.d)`),
        ...unattributedFiles.map((file) => `${posix.join(pluginFolder, file)} opens with no // Copyright line naming its publisher and a year other than Epic Games (Fab 4.3.6.1.b)`),
        ...folders.flatMap((folder) => (NxWorkspace.isContained(posix.relative('Source/ThirdParty', folder)) ? [] : [`installed package folder ${folder} sits outside Source/ThirdParty/ (Fab 4.3.7.3.d)`])),
        ...checkPaths([...baseKeys]),
    ];
    const enginePackages = yield* Effect.forEach(
        engines,
        Effect.fnUntraced(function* ({ version }) {
            const packaging = resolve(root, packageFolder, version, name);
            const libraries = (yield* Effect.forEach(folders, (folder) => Effect.map(install.files(join(packaging, folder)), place(packaging, folder)), { concurrency: 'unbounded' })).flat().filter(keepEntry);
            const entries = new Map([...libraries, ...baseEntries]);
            const findings = checkPaths(Array.dedupe(libraries.map(([file]) => file).filter((file) => !baseKeys.has(file))));
            return { version, entries, findings };
        }),
        { concurrency: 'unbounded' },
    );
    const issues = Array.dedupe([...descriptorFindings, ...enginePackages.flatMap(Struct.get('findings'))]);
    yield* Array.isReadonlyArrayNonEmpty(issues) ? Effect.fail(NxError.of({ _tag: 'Refused', findings: issues }, descriptor)) : Effect.void;
    yield* archive === undefined
        ? Effect.void
        : Effect.gen(function* () {
              const scratch = yield* fs.makeTempDirectoryScoped();
              const stagedArchive = join(scratch, 'archive');
              yield* fs.makeDirectory(stagedArchive);
              yield* Effect.forEach(
                  enginePackages,
                  Effect.fnUntraced(function* ({ version, entries }) {
                      const descriptorFile = join(scratch, `${version}-${base}`);
                      yield* fs.writeFileString(
                          descriptorFile,
                          NxWorkspace.editJson(text, [
                              [['EngineVersion'], `${version}.0`],
                              [['nx'], undefined],
                          ]),
                      );
                      yield* ZipArchive.write(join(stagedArchive, `${name}-${version}.zip`), new Map([...entries, [posix.join(name, base), descriptorFile]]));
                  }),
                  { concurrency: 'unbounded', discard: true },
              );
              yield* install([[stagedArchive, resolve(root, archive)]]);
          });
}, Effect.scoped);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const unrealExecutor = executor(Options, function* (options, { host, root, project }) {
    const fs = yield* FileSystem.FileSystem;
    const { descriptor, dependencies, compilationDatabaseFolders, prefixes, report, archive, __unparsed__ } = options;
    const { editors, engines } = yield* resolveEditors(root, options.projects);
    const shell = { cwd: root, stdout: 'inherit', stderr: 'inherit' } as const;
    yield* Effect.forEach(Array.cartesian(Array.fromNullishOr(options.prefix), engines), ([prefix, engine]) => installPrefix(root, project, prefix, engine), { discard: true });
    const plugin = resolve(root, descriptor ?? '');
    const { dir, name } = parse(plugin);
    yield* Effect.validate(
        options.buildArguments.length > 0 ? editors : [],
        (editor) =>
            Effect.andThen(
                stagePrefixes(root, prefixes, editor),
                runProcess([join(editor.scripts, 'RunUBT.sh'), '-TargetType=Editor', editor.host.name, `-Project=${editor.project}`, '-WaitMutex', '-NoHotReload', ...options.buildArguments, ...(compilationDatabaseFolders.length > 0 ? [`-OutputDir=${dir}`] : []), ...(report === undefined ? __unparsed__ : [])], shell),
            ),
        { discard: true },
    );
    yield* Effect.forEach(
        compilationDatabaseFolders.filter(Predicate.not(NxWorkspace.isContained)).map((folder) => resolve(dir, folder)),
        (folder) => Effect.when(fs.copyFile(join(dir, 'compile_commands.json'), join(folder, 'compile_commands.json')), fs.exists(folder)),
        { discard: true },
    );
    yield* Effect.forEach(
        Array.cartesian(Array.fromNullishOr(options.package), engines),
        Effect.fnUntraced(function* ([{ folder, log }, engine]) {
            const destination = resolve(root, folder, engine.version, name);
            yield* fs.makeDirectory(dirname(destination), { recursive: true });
            const stagedPackage = join(yield* fs.makeTempDirectoryScoped({ directory: dirname(destination) }), name);
            yield* stagePrefixes(root, prefixes, engine);
            yield* runProcess([join(engine.scripts, 'RunUAT.sh'), 'BuildPlugin', `-Plugin=${plugin}`, `-Package=${stagedPackage}`, '-StrictIncludes', ...dependencies.map((path) => `-Dependencies=${resolve(root, path)}`), ...__unparsed__], { ...shell, env: { uebp_LogFolder: resolve(root, log, engine.version) } });
            yield* install([[stagedPackage, destination]]);
        }, Effect.scoped),
        { discard: true },
    );
    yield* report === undefined ? Effect.void : runAutomation(root, name, report, editors, __unparsed__, shell);
    yield* descriptor !== undefined && (options.checkFab === true || archive !== undefined) ? packageFab(root, descriptor, plugin, options, engines) : Effect.void;
    const enablingProjects = new Set(options.enablingProjects.map((path) => resolve(root, path)));
    const placements = editors.filter((editor) => enablingProjects.has(editor.project)).map((editor) => [resolve(root, options.packageFolder, editor.version, name), join(dirname(editor.project), 'Plugins', name)] as const);
    yield* host(
        install(placements, (staged) => fs.writeFileString(join(staged, '.gitignore'), '*\n')),
        Effect.succeed({ command: ['sh', '-ec', 'while [ $# -gt 0 ]; do mkdir -p "${2%/*}"; rm -rf "$2"; cp -R "$1" "$2"; echo "*" > "$2/.gitignore"; shift 2; done', 'sh', ...placements.flat()] }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { unrealExecutor };
