import { hash } from 'node:crypto';
import { dirname, extname, join, parse, posix, resolve } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { FileLock, globWithWorkspaceContext } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, FileSystem, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Ini } from 'effect/encoding';
import { Engine } from '#/engine';
import { Manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const FAB_FOLDERS = new Set(['Config', 'Content', 'Resources', 'Source']);

// --- [TYPES] ---------------------------------------------------------------------------

type Context = { readonly root: string; readonly plugin: string; readonly dir: string; readonly base: string; readonly name: string; readonly descriptor: string; readonly text: string; readonly manifest: Manifest; readonly shell: { readonly cwd: string; readonly stdout: 'inherit'; readonly stderr: 'inherit' } };

const Report = Schema.fromJsonString(Schema.Struct({ tests: Schema.NonEmptyArray(Schema.Struct({ fullTestPath: Schema.String, state: Schema.String })) }));
const decodeFilter = Schema.decodeEffect(Schema.Struct({ FilterPlugin: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }));
const Strings = Schema.Array(Schema.String);
const Package = Schema.Struct(Struct.Record(['folder', 'log'], Schema.String));
const Prefix = Schema.Struct(Struct.Record(['tree', 'member', 'configuration', 'folder'], Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveEditors = Effect.fnUntraced(function* (root: string, hosts: readonly string[]) {
    const [editors, skips] = yield* Effect.partition(hosts, (at) => Effect.mapError(Engine.find(resolve(root, at)), (error) => ({ at, project: resolve(root, at), error })));
    yield* Effect.forEach(skips, ({ at, error }) => (editors.length === 0 ? Effect.fail(error) : Console.log(`skipped ${at}: ${error.message}`)), { discard: true });
    return { editors, engines: Array.dedupeWith(editors, (one, other) => one.root === other.root), skips };
});

const runUbt = Effect.fnUntraced(function* ({ root, dir, shell }: Context, editors: readonly Engine[], packages: Record.ReadonlyRecord<string, string>, args: readonly string[], databases: readonly string[], extra: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    yield* Effect.validate(
        editors,
        (editor) => Effect.andThen(stagePackages(root, packages, editor), run([join(editor.scripts, 'RunUBT.sh'), '-TargetType=Editor', editor.host, `-Project=${editor.project}`, '-WaitMutex', '-NoHotReload', ...args, ...(databases.length > 0 ? [`-OutputDir=${dir}`] : []), ...extra], shell)),
        { discard: true },
    );
    yield* Effect.forEach(
        databases.filter(Predicate.not(NxWorkspace.isContained)).map((at) => resolve(dir, at)),
        (at) => Effect.when(fs.copyFile(join(dir, 'compile_commands.json'), join(at, 'compile_commands.json')), fs.exists(at)),
        { discard: true },
    );
});

const installPrefix = Effect.fnUntraced(function* ({ root, shell }: Context, { tree, member, configuration, folder }: typeof Prefix.Type, engine: Engine) {
    const fs = yield* FileSystem.FileSystem;
    const build = resolve(root, yield* Config.NonEmptyString('CACHE_DIR').pipe(Config.withDefault('.cache')), 'cmake', `${configuration}-${hash('sha256', [tree, engine.digest].join('\n'))}`);
    yield* fs.makeDirectory(build, { recursive: true });
    const lock = new FileLock(join(build, '.lock'));
    yield* Effect.acquireRelease(
        Effect.sync(() => lock.tryLock()).pipe(
            Effect.tap((held) => (held ? Effect.void : Effect.promise(() => lock.wait()))),
            Effect.repeat({ until: (held) => held }),
        ),
        () => Effect.sync(() => lock.unlock()),
        { interruptible: true },
    );
    const staged = join(build, 'prefix');
    const cmake = { ...shell, cwd: join(root, tree), env: { UNREAL_ENGINE_ROOT: engine.root } };
    yield* fs.remove(staged, { recursive: true, force: true });
    yield* run(['cmake', '--fresh', '--preset', configuration, '-B', build, '-U', 'CMAKE_*_OUTPUT_DIRECTORY', '--install-prefix', staged], cmake);
    yield* run(['cmake', '--build', build, '--preset', configuration, '--target', posix.join(member, 'install')], cmake);
    yield* fs.writeFileString(join(staged, '.gitignore'), '*\n');
    yield* install([[staged, resolve(root, folder, engine.version)]]);
}, Effect.scoped);

const stagePackages = (root: string, packages: Record.ReadonlyRecord<string, string>, { version, host }: Engine) => install(Record.collect(packages, (destination, prefix) => [resolve(root, prefix, version), resolve(root, destination, host)] as const));

const buildPlugins = Effect.fnUntraced(function* ({ root, plugin, name, shell }: Context, { folder, log }: typeof Package.Type, packages: Record.ReadonlyRecord<string, string>, engines: readonly Engine[], dependencies: readonly string[], extra: readonly string[]) {
    yield* Effect.forEach(
        engines,
        Effect.fnUntraced(function* (engine) {
            yield* stagePackages(root, packages, engine);
            yield* run([join(engine.scripts, 'RunUAT.sh'), 'BuildPlugin', `-Plugin=${plugin}`, `-Package=${resolve(root, folder, engine.version, name)}`, '-StrictIncludes', ...dependencies.map((at) => `-Dependencies=${resolve(root, at)}`), ...extra], {
                ...shell,
                env: { uebp_LogFolder: resolve(root, log, engine.version) },
            });
        }),
        { discard: true },
    );
});

const runAutomation = Effect.fnUntraced(function* ({ root, name, shell }: Context, folder: string, editors: readonly Engine[], extra: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    yield* Effect.validate(
        editors,
        Effect.fnUntraced(function* (editor) {
            const host = parse(editor.project).name;
            const reports = resolve(root, folder, host);
            const log = join(reports, `${host}.log`);
            const crashes = Effect.forEach([editor.saved, join(dirname(editor.project), 'Saved')], (at) => fs.glob(posix.join(escapeGlob(at), 'Crashes', '*')), { concurrency: 'unbounded' }).pipe(Effect.map(Array.flatten));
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

const validateFab = Effect.fnUntraced(function* ({ root, dir, descriptor, base, name, text, manifest }: Context, dependencies: readonly string[], builds: string, engines: readonly Engine[]) {
    const fs = yield* FileSystem.FileSystem;
    const at = posix.dirname(descriptor);
    const sources = (yield* Effect.tryPromise({ try: () => globWithWorkspaceContext(root, [posix.join(escapeGlob(at), '**')]), catch: NxError.from({ _tag: 'Unavailable' }, descriptor) })).map((file) => posix.relative(at, file));
    const uncopyrighted = yield* Effect.filter(
        sources.filter((file) => /\.(?:[ch](?:pp|xx)?|cc|cs|hh|i(?:nl|pp)|mm?)$/v.test(file)),
        (file) => Effect.map(fs.readFileString(join(dir, file)), (content) => !/^\/\/ Copyright (?!.*Epic Games)(?=.*\b\d{4}\b)/v.test(content)),
        { concurrency: 'unbounded' },
    );
    const { FilterPlugin } = yield* decodeFilter(sources.includes('Config/FilterPlugin.ini') ? Ini.parse(yield* fs.readFileString(join(dir, 'Config', 'FilterPlugin.ini'))) : {});
    const folders = Record.keys(manifest.nx.packages);
    const place = (from: string, within = '') => Array.map((file: string) => [posix.join(name, normalizePath(within), normalizePath(file)), join(from, within, file)] as const);
    const stated = [
        ...(manifest.Modules.length > 0 ? [] : ['it declares no C++ module (Fab 4.3.6.1.c)']),
        ...manifest.Modules.flatMap(({ Name, PlatformAllowList, PlatformDenyList }) => (PlatformAllowList === undefined && PlatformDenyList === undefined ? [`module ${Name} lists no platforms (Fab 4.3.6.b)`] : [])),
        ...(manifest.FabURL === undefined ? ['it states no FabURL (Fab 4.3.6.c)'] : []),
        ...dependencies.map((dependency) => `it depends on workspace plug-in ${dependency}, where Fab takes engine plug-ins only (Fab 4.3.6.d)`),
        ...uncopyrighted.map((file) => `${posix.join(at, file)} opens with no // Copyright line naming its publisher and a year other than Epic Games (Fab 4.3.6.1.b)`),
        ...folders.flatMap((folder) => (NxWorkspace.isContained(posix.relative('Source/ThirdParty', folder)) ? [] : [`installed package folder ${folder} sits outside Source/ThirdParty/ (Fab 4.3.7.3.d)`])),
    ];
    const inspected = yield* Effect.forEach(
        engines,
        Effect.fnUntraced(function* ({ version, host }) {
            const written = join(yield* fs.makeTempDirectoryScoped(), base);
            const packaging = resolve(root, builds, version, name);
            yield* fs.writeFileString(written, NxWorkspace.editJson(text, [[['EngineVersion'], `${version}.0`]]));
            const libraries = yield* Effect.forEach(folders, (within) => Effect.map(install.files(join(packaging, within)), place(packaging, within)), { concurrency: 'unbounded' });
            const ignored = new Set(folders.map((within) => posix.join(name, within, host, '.gitignore')));
            const entries = new Map([...libraries.flat(), ...place(dir)(sources), [posix.join(name, base), written] as const].filter(([file]) => !ignored.has(file)));
            const archived = [...entries.keys()];
            const segments = archived.map((file) => file.split('/'));
            const findings = [
                ...archived.flatMap((file) => (/\.(?:exe|msi)$/iv.test(file) ? [`${file} is an .exe or .msi (Fab 4.3.6.1.e)`] : [])),
                ...Array.dedupe(segments.flatMap((parts) => (parts[1] === 'Source' && parts[2] === 'ThirdParty' ? [] : parts))).flatMap((segment) => (/^\w+(?:\.\w+)*$/v.test(segment) ? [] : [`${segment} holds a character other than an English letter, digit, or underscore (Fab 4.3.7.1.c)`])),
                ...archived.flatMap((file) => (/^[^\/]+\/(?:Binaries|Build|Intermediate|Saved)\//v.test(file) ? [`${file} is build output (Fab 4.3.7.3.a)`] : [])),
                ...Array.dedupe(segments.flatMap((segment) => (segment.length > 2 ? segment.slice(1, 2) : []))).flatMap((folder) =>
                    FAB_FOLDERS.has(folder) || Record.has(FilterPlugin, `/${folder}/...`) ? [] : [`${folder} is no Config, Content, Resources, or Source folder and Config/FilterPlugin.ini lists no /${folder}/... (Fab 4.3.7.3.b)`],
                ),
                ...archived.flatMap((file) => (file.length > 170 ? [`${file} has path length ${file.length}, past 170 (Fab 4.3.7.3.c)`] : [])),
            ];
            return { version, entries: [...entries].filter(([file]) => extname(file) !== '.map'), findings };
        }),
    );
    return yield* Array.match(Array.dedupe([...stated, ...inspected.flatMap(Struct.get('findings'))]), { onEmpty: () => Effect.succeed(inspected.map(({ version, entries }) => ({ version, entries }))), onNonEmpty: (issues) => Effect.fail(NxError.of({ _tag: 'Refused', findings: issues }, descriptor)) });
});

const writeArchives = Effect.fnUntraced(function* (folder: string, name: string, archives: readonly { readonly version: string; readonly entries: readonly (readonly [string, string])[] }[]) {
    const fs = yield* FileSystem.FileSystem;
    const staged = yield* fs.makeTempDirectoryScoped();
    yield* Effect.forEach(archives, ({ version, entries }) => ZipArchive.write(join(staged, `${name}-${version}.zip`), entries), { concurrency: 'unbounded', discard: true });
    yield* install([[staged, folder]]);
}, Effect.scoped);

const installUsers = Effect.fnUntraced(function* (root: string, builds: string, name: string, users: readonly string[], editors: readonly Engine[], skips: readonly { readonly project: string }[]) {
    yield* install(
        yield* Effect.forEach(
            users.map((at) => resolve(root, at)).filter((project) => !skips.some((skip) => skip.project === project)),
            Effect.fnUntraced(function* (project) {
                const { version } = editors.find((editor) => editor.project === project) ?? (yield* Engine.find(project));
                return [resolve(root, builds, version, name), join(dirname(project), 'Plugins', name)] as const;
            }),
        ),
    );
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const unreal = executor(
    Schema.Struct({
        descriptor: Schema.String.annotate({ description: '.uproject or .uplugin, relative to the workspace root as each other path' }),
        hosts: executor.defaulted(Strings, [], '.uproject files loading the descriptor, their engine associations naming its engines'),
        dependencies: executor.defaulted(Strings, [], 'Plug-ins passed to BuildPlugin as -Dependencies'),
        arguments: executor.defaulted(Strings, [], 'Build configuration, then UnrealBuildTool arguments, for the editor target of each host, none building no editor'),
        databases: executor.defaulted(Strings, [], 'Plug-in folders relative to the .uproject, those outside it receiving a copy of its compile_commands.json, none writing no database'),
        prefix: Schema.optionalKey(Prefix).annotate({ description: 'CMake tree, member folder and preset installed for the engine of the hosts, and the folder receiving a prefix per engine release, absent installing none' }),
        packages: executor.defaulted(Schema.Record(Schema.String, Schema.String), {}, 'Folders of plug-in sources, each receiving under its host platform the prefix installed for the engine in its value before a compile'),
        package: Schema.optionalKey(Package).annotate({ description: 'Folder BuildPlugin writes a package per engine release into, and the folder receiving the AutomationTool logs of each release, absent packaging nothing' }),
        report: Schema.optionalKey(Schema.String).annotate({ description: 'Folder receiving the automation report and editor log of each host, absent running no tests' }),
        checkFab: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Validates Fab store packaging rules without writing archives' }),
        archive: Schema.optionalKey(Schema.String).annotate({ description: 'Folder emptied, then receiving a Fab-validated source archive per engine, absent archiving nothing' }),
        builds: executor.defaulted(Schema.String, '.', 'Folder of BuildPlugin packages that checks, archives, and installs read'),
        users: executor.defaulted(Strings, [], '.uproject files enabling a plug-in from elsewhere, each receiving the package of its engine'),
        engineIdentity: Schema.optionalKey(Schema.String).annotate({ description: 'Graph-stamped digest of engine Build.version and compiler identity for cache keying' }),
    }).annotate({ description: 'Installs CMake prefixes of native packages and runs Unreal Engine builds, clang database generation, static analysis, Fab checks, automation tests, packaging, and installation across each host engine' }),
    function* ({ descriptor, hosts, dependencies, databases, prefix, packages, report, checkFab, archive, builds, users, __unparsed__, ...options }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const plugin = resolve(root, descriptor);
        const { dir, base, name } = parse(plugin);
        const text = yield* fs.readFileString(plugin);
        const manifest = yield* NxWorkspace.decode(Manifest.Json, descriptor)(text);
        const ctx: Context = { root, plugin, dir, base, name, descriptor, text, manifest, shell: { cwd: root, stdout: 'inherit', stderr: 'inherit' } };
        const { editors, engines, skips } = yield* resolveEditors(root, hosts);
        yield* prefix === undefined ? Effect.void : Effect.forEach(Array.take(engines, 1), (engine) => installPrefix(ctx, prefix, engine), { discard: true });
        yield* Array.isReadonlyArrayNonEmpty(options.arguments) ? runUbt(ctx, editors, packages, options.arguments, databases, report === undefined ? __unparsed__ : []) : Effect.void;
        yield* options.package === undefined ? Effect.void : buildPlugins(ctx, options.package, packages, engines, dependencies, __unparsed__);
        yield* report === undefined ? Effect.void : runAutomation(ctx, report, editors, __unparsed__);
        const archives = yield* checkFab === true || archive !== undefined ? validateFab(ctx, dependencies, builds, engines) : Effect.sync(Array.empty);
        yield* archive === undefined ? Effect.void : writeArchives(resolve(root, archive), name, archives);
        yield* users.length > 0 ? installUsers(root, builds, name, users, editors, skips) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { unreal };
