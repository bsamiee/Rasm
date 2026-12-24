import { dirname, extname, join, parse, posix, resolve } from 'node:path';
import { escapeGlob, normalizePath, type ProjectGraphProjectNode } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Engine } from '#/engine';
import { Manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const BUILD_FOLDERS = new Set(['Binaries', 'Build', 'DerivedDataCache', 'Intermediate', 'Saved']);
const FAB_FOLDERS = new Set(['Config', 'Content', 'Resources', 'Source']);
const HOST_NAMES = Record.values(Engine.hosts).map(Struct.get('name'));

// --- [TYPES] ---------------------------------------------------------------------------

const Report = Manifest.fromJson(Schema.Struct({ tests: Schema.NonEmptyArray(Schema.Struct({ fullTestPath: Schema.String, state: Schema.String })) }));
const decodeFilter = Schema.decodeEffect(Schema.Struct({ FilterPlugin: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }));
const Strings = Schema.Array(Schema.String);
const Package = Schema.Struct(Struct.Record(['folder', 'log'], Schema.String));
const Prefix = Schema.Struct(Struct.Record(['tree', 'configuration', 'folder'], Schema.String));
const Options = Schema.Struct({
    descriptor: Schema.optionalKey(Schema.String).annotate({ description: '.uproject or .uplugin, relative to the workspace root as each other path, absent when installing a CMake prefix alone' }),
    hosts: executor.defaulted(Strings, [], '.uproject files loading the descriptor, their engine associations naming its engines'),
    dependencies: executor.defaulted(Strings, [], 'Plug-ins passed to BuildPlugin as -Dependencies'),
    arguments: executor.defaulted(Strings, [], 'Build configuration, then UnrealBuildTool arguments, for the editor target of each host, none building no editor'),
    databases: executor.defaulted(Strings, [], 'Plug-in folders relative to the .uproject, those outside it receiving a copy of its compile_commands.json, none writing no database'),
    prefix: Schema.optionalKey(Prefix).annotate({ description: 'CMake tree and preset the project installs from for the engine of the hosts, and the folder receiving a prefix per engine release, absent installing none' }),
    packages: executor.defaulted(Schema.Record(Schema.String, Schema.String), {}, 'Folders of plug-in sources, each receiving under its host platform the prefix installed for the engine in its value before a compile'),
    package: Schema.optionalKey(Package).annotate({ description: 'Folder BuildPlugin writes a package per engine release into, and the folder receiving the AutomationTool logs of each release, absent packaging nothing' }),
    report: Schema.optionalKey(Schema.String).annotate({ description: 'Folder receiving the automation report and editor log of each host, absent running no tests' }),
    checkFab: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Validates Fab store packaging rules without writing archives' }),
    archive: Schema.optionalKey(Schema.String).annotate({ description: 'Folder emptied, then receiving a Fab-validated source archive per engine, absent archiving nothing' }),
    builds: executor.defaulted(Schema.String, '.', 'Folder of BuildPlugin packages that checks, archives, and installs read'),
    users: executor.defaulted(Strings, [], '.uproject files enabling a plug-in from elsewhere, each receiving the package of its engine'),
    engineIdentity: Schema.optionalKey(Schema.String).annotate({ description: 'Graph-stamped digest of engine Build.version and compiler identity for cache keying' }),
}).annotate({ description: 'Installs CMake prefixes of native packages and runs Unreal Engine builds, clang database generation, static analysis, Fab checks, automation tests, packaging, and installation across each host engine' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveEditors = Effect.fnUntraced(function* (root: string, hosts: readonly string[], subject: string) {
    const [editors, skips] = yield* Effect.partition(hosts, (at) => Effect.mapError(Engine.find(resolve(root, at)), (error) => ({ at, project: resolve(root, at), error })));
    yield* editors.length === 0 ? Effect.fail(skips[0]?.error ?? NxError.of({ _tag: 'Missing', expected: 'at least one host .uproject' }, subject)) : Effect.forEach(skips, ({ at, error }) => Console.log(`skipped ${at}: ${error.message}`), { discard: true });
    const engines = Array.dedupeWith(editors, (one, other) => one.root === other.root);
    const ambiguous = Record.toEntries(Array.groupBy(engines, Struct.get('version'))).find(([, group]) => group.length > 1);
    yield* ambiguous === undefined ? Effect.void : Effect.fail(NxError.of({ _tag: 'Ambiguous', candidates: Array.map(ambiguous[1], Struct.get('root')) }, ambiguous[0]));
    return { editors, engines, skips };
});

const installPrefix = Effect.fnUntraced(function* (root: string, project: ProjectGraphProjectNode, { tree, configuration, folder }: typeof Prefix.Type, engine: Engine) {
    const [fs, { CMakeTree }] = yield* Effect.all([FileSystem.FileSystem, Effect.promise(() => import('@rasm/nx-cpp/cmake-tree'))]);
    const { prefix, staged } = yield* new CMakeTree({ workspaceRoot: root, tree, environment: { UNREAL_ENGINE_ROOT: engine.root } }).stage(project, { configure: configuration, build: ['--preset', configuration] }, ['--prefix', resolve(root, folder, engine.version)]);
    yield* fs.writeFileString(join(staged, '.gitignore'), '*\n');
    yield* install([[staged, prefix]]);
}, Effect.scoped);

const stagePackages = (root: string, packages: Record.ReadonlyRecord<string, string>, { version, host }: Engine) => (Record.isEmptyReadonlyRecord(packages) ? Effect.void : install(Record.collect(packages, (destination, prefix) => [resolve(root, prefix, version), resolve(root, destination, host)] as const)));

const runAutomation = Effect.fnUntraced(function* (root: string, name: string, folder: string, editors: readonly Engine[], extra: readonly string[], shell: { readonly cwd: string; readonly stdout: 'inherit'; readonly stderr: 'inherit' }) {
    const fs = yield* FileSystem.FileSystem;
    yield* Effect.validate(
        editors,
        Effect.fnUntraced(function* (editor) {
            const host = parse(editor.project).name;
            const reports = resolve(root, folder, host);
            const log = join(reports, `${host}.log`);
            const crashes = Effect.map(
                Effect.forEach([editor.saved, join(dirname(editor.project), 'Saved')], (at) => Effect.map(NxWorkspace.list(join(at, 'Crashes')), (entries) => entries.map((entry) => join(at, 'Crashes', entry))), { concurrency: 'unbounded' }),
                Array.flatten,
            );
            yield* fs.remove(reports, { recursive: true, force: true });
            const before = yield* crashes;
            const execution = yield* Effect.result(run([join(editor.binaries, 'UnrealEditor-Cmd'), editor.project, `-ExecCmds=Automation RunTests ^${name}.;Quit`, '-nullrhi', '-unattended', '-nosplash', `-ReportExportPath=${reports}`, `-abslog=${log}`, ...extra], shell));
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

const packageFab = Effect.fnUntraced(function* (root: string, descriptor: string, plugin: string, text: string, manifest: Manifest, { dependencies, builds, archive }: typeof Options.Type, engines: readonly Engine[]) {
    const fs = yield* FileSystem.FileSystem;
    const { dir, base, name } = parse(plugin);
    const at = posix.dirname(descriptor);
    const sources = (yield* Effect.tryPromise({ try: () => globWithWorkspaceContext(root, [posix.join(escapeGlob(at), '**')]), catch: NxError.from({ _tag: 'Unavailable' }, descriptor) })).map((file) => posix.relative(at, file));
    const uncopyrighted = yield* Effect.filter(
        sources.filter((file) => /\.(?:[ch](?:pp|xx)?|cc|cs|hh|i(?:nl|pp)|mm?)$/v.test(file)),
        (file) => Effect.map(fs.readFileString(join(dir, file)), (content) => !/^\/\/ Copyright (?!.*Epic Games)(?=.*\b\d{4}\b)/v.test(Manifest.stripBom(content))),
        { concurrency: 'unbounded' },
    );
    const { FilterPlugin } = yield* decodeFilter(sources.includes('Config/FilterPlugin.ini') ? Manifest.parseIni(yield* fs.readFileString(join(dir, 'Config', 'FilterPlugin.ini'))) : {});
    const folders = Record.keys(manifest.nx.packages);
    const ignored = new Set(folders.flatMap((within) => HOST_NAMES.map((host) => posix.join(name, within, host, '.gitignore'))));
    const place = (from: string, within = '') => Array.map((file: string) => [posix.join(name, normalizePath(within), normalizePath(file)), join(from, within, file)] as const);
    const keepEntry = ([file]: readonly [string, string]) => !ignored.has(file) && extname(file) !== '.map';
    const checkPaths = (archived: readonly string[]) => {
        const segments = archived.map((file) => file.split('/'));
        return [
            ...archived.flatMap((file) => (/\.(?:exe|msi)$/iv.test(file) ? [`${file} is an .exe or .msi (Fab 4.3.6.1.e)`] : [])),
            ...Array.dedupe(segments.flatMap((parts) => (parts[1] === 'Source' && parts[2] === 'ThirdParty' ? [] : parts))).flatMap((segment) => (/^\w+(?:\.\w+)*$/v.test(segment) ? [] : [`${segment} holds a character other than an English letter, digit, or underscore (Fab 4.3.7.1.c)`])),
            ...archived.flatMap((file, index) => (BUILD_FOLDERS.has(segments[index]?.[1] ?? '') ? [`${file} is build output (Fab 4.3.7.3.a)`] : [])),
            ...Array.dedupe(segments.flatMap((parts) => (parts.length > 2 ? parts.slice(1, 2) : []))).flatMap((folder) =>
                FAB_FOLDERS.has(folder) || BUILD_FOLDERS.has(folder) || Record.has(FilterPlugin, `/${folder}/...`) ? [] : [`${folder} is no Config, Content, Resources, or Source folder and Config/FilterPlugin.ini lists no /${folder}/... (Fab 4.3.7.3.b)`],
            ),
            ...archived.flatMap((file) => (file.length > 170 ? [`${file} has path length ${file.length}, past 170 (Fab 4.3.7.3.c)`] : [])),
        ];
    };
    const baseEntries = [...place(dir)(sources), [posix.join(name, base), plugin] as const].filter(keepEntry);
    const baseKeys = new Set(baseEntries.map(([file]) => file));
    const stated = [
        ...(manifest.Modules.length > 0 ? [] : ['it declares no C++ module (Fab 4.3.6.1.c)']),
        ...manifest.Modules.flatMap(({ Name, PlatformAllowList, PlatformDenyList }) => ((PlatformAllowList?.length ?? 0) === 0 && (PlatformDenyList?.length ?? 0) === 0 ? [`module ${Name} lists no platforms (Fab 4.3.6.b)`] : [])),
        ...(String.isNonEmpty(manifest.FabURL?.trim() ?? '') ? [] : ['it states no FabURL (Fab 4.3.6.c)']),
        ...dependencies.map((dependency) => `it depends on workspace plug-in ${dependency}, where Fab takes engine plug-ins only (Fab 4.3.6.d)`),
        ...uncopyrighted.map((file) => `${posix.join(at, file)} opens with no // Copyright line naming its publisher and a year other than Epic Games (Fab 4.3.6.1.b)`),
        ...folders.flatMap((folder) => (NxWorkspace.isContained(posix.relative('Source/ThirdParty', folder)) ? [] : [`installed package folder ${folder} sits outside Source/ThirdParty/ (Fab 4.3.7.3.d)`])),
        ...checkPaths([...baseKeys]),
    ];
    const inspected = yield* Effect.forEach(
        engines,
        Effect.fnUntraced(function* ({ version }) {
            const packaging = resolve(root, builds, version, name);
            const libraries = (yield* Effect.forEach(folders, (within) => Effect.map(install.files(join(packaging, within)), place(packaging, within)), { concurrency: 'unbounded' })).flat().filter(keepEntry);
            const entries = new Map([...libraries, ...baseEntries]);
            const findings = checkPaths(Array.dedupe(libraries.map(([file]) => file).filter((file) => !baseKeys.has(file))));
            return { version, entries, findings };
        }),
        { concurrency: 'unbounded' },
    );
    const issues = Array.dedupe([...stated, ...inspected.flatMap(Struct.get('findings'))]);
    yield* Array.isReadonlyArrayNonEmpty(issues) ? Effect.fail(NxError.of({ _tag: 'Refused', findings: issues }, descriptor)) : Effect.void;
    yield* archive === undefined
        ? Effect.void
        : Effect.gen(function* () {
              const scratch = yield* fs.makeTempDirectoryScoped();
              const staged = join(scratch, 'archive');
              yield* fs.makeDirectory(staged);
              yield* Effect.forEach(
                  inspected,
                  Effect.fnUntraced(function* ({ version, entries }) {
                      const written = join(scratch, `${version}-${base}`);
                      yield* fs.writeFileString(
                          written,
                          NxWorkspace.editJson(text, [
                              [['EngineVersion'], `${version}.0`],
                              [['nx'], undefined],
                          ]),
                      );
                      yield* ZipArchive.write(join(staged, `${name}-${version}.zip`), new Map([...entries, [posix.join(name, base), written]]));
                  }),
                  { concurrency: 'unbounded', discard: true },
              );
              yield* install([[staged, resolve(root, archive)]]);
          });
}, Effect.scoped);

const runDescriptor = Effect.fnUntraced(function* (root: string, descriptor: string, options: typeof Options.Type & { readonly __unparsed__: readonly string[] }, editors: readonly Engine[], engines: readonly Engine[], skips: readonly { readonly project: string }[]) {
    const fs = yield* FileSystem.FileSystem;
    const plugin = resolve(root, descriptor);
    const { dir, name } = parse(plugin);
    const text = yield* fs.readFileString(plugin);
    const manifest = yield* NxWorkspace.decode(Manifest.Json, descriptor)(text);
    const shell = { cwd: root, stdout: 'inherit', stderr: 'inherit' } as const;
    const { dependencies, databases, packages, report, checkFab, archive, builds, users, __unparsed__ } = options;
    yield* Array.isReadonlyArrayNonEmpty(options.arguments)
        ? Effect.andThen(
              Effect.validate(
                  editors,
                  (editor) =>
                      Effect.andThen(
                          stagePackages(root, packages, editor),
                          run([join(editor.scripts, 'RunUBT.sh'), '-TargetType=Editor', editor.host, `-Project=${editor.project}`, '-WaitMutex', '-NoHotReload', ...options.arguments, ...(databases.length > 0 ? [`-OutputDir=${dir}`] : []), ...(report === undefined ? __unparsed__ : [])], shell),
                      ),
                  { discard: true },
              ),
              Effect.forEach(
                  databases.filter(Predicate.not(NxWorkspace.isContained)).map((at) => resolve(dir, at)),
                  (at) => Effect.when(fs.copyFile(join(dir, 'compile_commands.json'), join(at, 'compile_commands.json')), fs.exists(at)),
                  { discard: true },
              ),
          )
        : Effect.void;
    const pkg = options.package;
    yield* pkg === undefined
        ? Effect.void
        : Effect.forEach(
              engines,
              Effect.fnUntraced(function* (engine) {
                  const destination = resolve(root, pkg.folder, engine.version, name);
                  yield* fs.makeDirectory(dirname(destination), { recursive: true });
                  const stage = yield* fs.makeTempDirectoryScoped({ directory: dirname(destination) });
                  const staged = join(stage, name);
                  yield* fs.makeDirectory(staged);
                  yield* stagePackages(root, packages, engine);
                  yield* run([join(engine.scripts, 'RunUAT.sh'), 'BuildPlugin', `-Plugin=${plugin}`, `-Package=${staged}`, '-StrictIncludes', ...dependencies.map((at) => `-Dependencies=${resolve(root, at)}`), ...__unparsed__], { ...shell, env: { uebp_LogFolder: resolve(root, pkg.log, engine.version) } });
                  yield* install([[staged, destination]]);
              }, Effect.scoped),
              { discard: true },
          );
    yield* report === undefined ? Effect.void : runAutomation(root, name, report, editors, __unparsed__, shell);
    yield* checkFab === true || archive !== undefined ? packageFab(root, descriptor, plugin, text, manifest, options, engines) : Effect.void;
    const skipped = new Set(skips.map(Struct.get('project')));
    yield* Array.match(
        users.map((at) => resolve(root, at)).filter((at) => !skipped.has(at)),
        {
            onEmpty: () => Effect.void,
            onNonEmpty: (targets) =>
                Effect.flatMap(
                    Effect.forEach(
                        targets,
                        Effect.fnUntraced(function* (at) {
                            const { version } = editors.find((editor) => editor.project === at) ?? (yield* Engine.find(at));
                            return [resolve(root, builds, version, name), join(dirname(at), 'Plugins', name)] as const;
                        }),
                    ),
                    (pairs) => install(pairs, (staged) => fs.writeFileString(join(staged, '.gitignore'), '*\n')),
                ),
        },
    );
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const unreal = executor(Options, function* (options, { root, project }) {
    const { editors, engines, skips } = yield* resolveEditors(root, options.hosts, options.descriptor ?? project.name);
    const { prefix } = options;
    yield* prefix === undefined ? Effect.void : Effect.forEach(engines, (engine) => installPrefix(root, project, prefix, engine), { discard: true });
    yield* Array.isReadonlyArrayNonEmpty(options.arguments) || options.package !== undefined || options.report !== undefined || options.checkFab === true || options.archive !== undefined || options.users.length > 0
        ? runDescriptor(root, yield* Effect.fromOption(Option.fromUndefinedOr(options.descriptor), () => NxError.of({ _tag: 'Missing', expected: 'descriptor' }, project.name)), options, editors, engines, skips)
        : Effect.void;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { unreal };
