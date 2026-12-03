import { hash } from 'node:crypto';
import { posix } from 'node:path';
import { env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob } from '@nx/devkit';
import { createTaskId, quoteShellArg } from '@nx/devkit/internal';
import { globbed, inside } from '@rasm/nx/files';
import { install } from '@rasm/nx/install';
import { executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Cause, Console, Effect, FileSystem, Glob, Path, Predicate, Record, Result, Schema } from 'effect';
import { Ini } from 'effect/encoding';
import { applyEdits, modify } from 'jsonc-parser';
import { engine, identity } from '#/engine';
import { copy, Linked, zip } from '#/host-packages';

// --- [MODELS] --------------------------------------------------------------------------

const Report = Schema.fromJsonString(Schema.Struct({ tests: Schema.NonEmptyArray(Schema.Struct({ fullTestPath: Schema.String, state: Schema.String })) }));
const Platforms = Schema.String.pipe(Schema.Array, Schema.optionalKey);
const Listed = Schema.Struct({ FabURL: Schema.optionalKey(Schema.String), Modules: Schema.Array(Schema.Struct({ Name: Schema.String, PlatformAllowList: Platforms, PlatformDenyList: Platforms })) });
const Filter = Schema.Struct({ FilterPlugin: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const check = ({ FabURL, Modules }: typeof Listed.Type, dependencies: readonly string[], packages: readonly string[], code: readonly { readonly file: string; readonly text: string }[], archived: readonly string[], { FilterPlugin }: typeof Filter.Type) => {
    const segments = archived.map((file) => file.split('/'));
    const named = segments.filter(([, ...rest]) => !inside('Source/ThirdParty')(rest.join('/'))).flat();
    return [
        ...(Modules.length > 0 ? [] : ['it declares no C++ module (Fab 4.3.6.1.c)']),
        ...Modules.filter(({ PlatformAllowList, PlatformDenyList }) => PlatformAllowList === undefined && PlatformDenyList === undefined).map(({ Name }) => `module ${Name} lists no platforms (Fab 4.3.6.b)`),
        ...(FabURL === undefined ? ['it states no FabURL (Fab 4.3.6.c)'] : []),
        ...dependencies.map((at) => `it depends on workspace plug-in ${at}, where Fab takes engine plug-ins alone (Fab 4.3.6.d)`),
        ...code.filter(({ text }) => !/^\/\/ Copyright (?!.*Epic Games)(?=.*\b\d{4}\b)/u.test(text)).map(({ file }) => `${file} opens with no // Copyright line naming its publisher and a year other than Epic Games (Fab 4.3.6.1.b)`),
        ...archived.filter((file) => /\.(?:exe|msi)$/iu.test(file)).map((file) => `${file} is an .exe or .msi (Fab 4.3.6.1.e)`),
        ...Array.dedupe(named.filter((segment) => !/^\w+(?:\.\w+)*$/u.test(segment))).map((segment) => `${segment} holds a character other than an English letter, digit, or underscore (Fab 4.3.7.1.c)`),
        ...archived.filter((file) => /^[^/]+\/(?:Binaries|Build|Intermediate|Saved)\//u.test(file)).map((file) => `${file} is build output (Fab 4.3.7.3.a)`),
        ...Array.dedupe(segments.flatMap((segment) => segment.slice(1, -1).slice(0, 1)))
            .filter((folder) => !(['Config', 'Content', 'Resources', 'Source'].includes(folder) || Object.hasOwn(FilterPlugin, `/${folder}/...`)))
            .map((folder) => `${folder} is no Config, Content, Resources, or Source folder and Config/FilterPlugin.ini lists no /${folder}/... (Fab 4.3.7.3.b)`),
        ...archived.filter(({ length }) => length > 170).map((file) => `${file} has path length ${file.length}, past 170 (Fab 4.3.7.3.c)`),
        ...packages.filter(Predicate.not(inside('Source/ThirdParty'))).map((folder) => `installed package folder ${folder} sits outside Source/ThirdParty/ (Fab 4.3.7.3.d)`),
    ];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        descriptor: Schema.String.annotate({ description: 'Project .uproject or plug-in .uplugin, relative to the workspace root' }),
        hosts: Schema.Array(Schema.String).annotate({ description: '.uproject files loading the descriptor, whose engine associations name each engine it builds, tests, and packs on', default: [] }),
        dependencies: Schema.Array(Schema.String).annotate({ description: 'Workspace plug-ins a .uplugin names, passed to BuildPlugin as -Dependencies', default: [] }),
        packages: Linked.annotate({
            description:
                'Install target per folder of a .uplugin, each run through nx run before BuildPlugin after typegen--cmake records the tree of its configuration, with UNREAL_ENGINE_ROOT naming the engine, CMAKE_SYSTEM_ENVIRONMENT_ID extended by its Build.version and the first --version line of its compiler, and its install folder under --prefix',
            default: {},
        }),
        arguments: Schema.Array(Schema.String).annotate({ description: 'Build configuration, then UnrealBuildTool arguments, the editor target of each host is built with, none building no editor', default: [] }),
        databases: Schema.Array(Schema.String).annotate({ description: 'Plug-in folders, relative to the folder of a .uproject, each existing one outside it receiving the compile_commands.json written beside the .uproject, none writing no database', default: [] }),
        package: Schema.optionalKey(Schema.String).annotate({ description: 'Workspace-relative folder BuildPlugin packages a .uplugin into, one folder per engine release, absent packaging nothing' }),
        report: Schema.optionalKey(Schema.String).annotate({ description: 'Workspace-relative folder receiving the automation report and editor log of each host, absent running no tests' }),
        archive: Schema.optionalKey(Schema.String).annotate({ description: 'Workspace-relative folder receiving the source archive of each engine, emptied first, absent archiving nothing' }),
        builds: Schema.String.annotate({ description: 'Workspace-relative folder of BuildPlugin packages archives and installs read', default: '.' }),
        users: Schema.Array(Schema.String).annotate({ description: '.uproject files enabling a plug-in outside their plug-in folders, each receiving the package of its engine', default: [] }),
        __unparsed__: Words,
    }).annotate({
        title: 'Unreal',
        description:
            "Runs each operation its target states over a .uproject or .uplugin: UnrealBuildTool over the editor target of each host, the compile database of a .uproject, a package through AutomationTool's BuildPlugin with strict includes once per engine after each package the descriptor maps to a folder installs there under a .gitignore holding *, the automation tests named after a plug-in through UnrealEditor-Cmd in each host read from the exported report, a zip of the tracked sources with those installed packages and the engine's EngineVersion once per engine after the Fab store checks pass, and a copy of the package into the Plugins folder of each user project, swapped in for the one installed there; a host whose engine is absent is skipped where another loads",
    }),
    function* ({ descriptor, hosts, dependencies, packages, arguments: stated, databases, package: packaged, report, archive, builds, users, __unparsed__: words }, { root }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const [plugin, folder, name] = [path.resolve(root, descriptor), path.resolve(root, path.dirname(descriptor)), path.basename(descriptor, path.extname(descriptor))];
        const locate = (at: string) => Effect.map(engine(path.resolve(root, at)), (found) => ({ ...found, project: path.resolve(root, at) }));
        const [loading, absent] = yield* Effect.partition(hosts, (at) => Effect.mapError(locate(at), (error) => ({ at, error })));
        yield* Effect.forEach(absent, ({ at, error }) => (loading.length === 0 ? Effect.fail(error) : Console.log(`Skipped ${at}: ${error.message}`)), { discard: true });
        const engines = Array.dedupeWith(loading, (one, other) => one.root === other.root);
        if (stated.length > 0) {
            const given = ['-WaitMutex', '-NoHotReload', ...stated, ...(databases.length > 0 ? [`-OutputDir=${folder}`] : []), ...(report === undefined ? words : [])];
            yield* Effect.forEach(loading, ({ project, scripts, platform }) => spawned([path.join(scripts, 'RunUBT.sh'), '-TargetType=Editor', platform, `-Project=${project}`, ...given], { cwd: root }), { discard: true });
        }
        const beside = yield* Effect.filter(databases.map((at) => path.resolve(folder, at)).filter(Predicate.not(inside(folder))), (at) => fs.exists(at));
        yield* Effect.forEach(beside, (at) => fs.copyFile(path.join(folder, 'compile_commands.json'), path.join(at, 'compile_commands.json')), { discard: true });
        if (packaged !== undefined) {
            yield* Effect.forEach(
                engines,
                Effect.fnUntraced(function* (each) {
                    const variables = { UNREAL_ENGINE_ROOT: each.root, CMAKE_SYSTEM_ENVIRONMENT_ID: hash('sha256', [env['CMAKE_SYSTEM_ENVIRONMENT_ID'] ?? '', yield* identity(each)].join('\n')) };
                    const nx = (args: readonly string[]) => spawned([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx.js')), ...args], { cwd: root, env: variables, stdout: 'inherit', stderr: 'inherit' });
                    yield* Effect.forEach(
                        Record.toEntries(packages),
                        Effect.fnUntraced(function* ([at, { project, target, configuration }]) {
                            const prefix = path.join(folder, at, each.platform);
                            yield* fs.remove(prefix, { recursive: true, force: true });
                            yield* nx(['run-many', '--targets=typegen--cmake', ...(configuration === undefined ? [] : [`--configuration=${configuration}`])]);
                            yield* nx(['run', createTaskId(project, target, configuration), `--args=--prefix ${quoteShellArg(prefix)}`]);
                            yield* fs.writeFileString(path.join(prefix, '.gitignore'), '*\n');
                        }),
                        { discard: true },
                    );
                    yield* spawned([path.join(each.scripts, 'RunUAT.sh'), 'BuildPlugin', `-Plugin=${plugin}`, `-Package=${path.resolve(root, packaged, each.version, name)}`, '-StrictIncludes', ...dependencies.map((at) => `-Dependencies=${path.resolve(root, at)}`), ...words], { cwd: root });
                }),
                { discard: true },
            );
        }
        if (report !== undefined) {
            yield* Effect.forEach(
                loading,
                Effect.fnUntraced(function* ({ project, saved, binaries }) {
                    const host = path.basename(project, '.uproject');
                    const exported = path.resolve(root, report, host);
                    const log = path.join(exported, `${host}.log`);
                    const crashes = Effect.map(
                        Effect.forEach([saved, path.join(path.dirname(project), 'Saved')], (at) => fs.glob(path.join(Glob.escape(at), 'Crashes', '*'))),
                        Array.flatten,
                    );
                    yield* fs.remove(exported, { recursive: true, force: true });
                    const before = yield* crashes;
                    const exited = yield* Effect.result(spawned([path.join(binaries, 'UnrealEditor-Cmd'), project, `-ExecCmds=Automation RunTests ^${name}.;Quit`, '-nullrhi', '-unattended', '-nosplash', `-ReportExportPath=${exported}`, `-abslog=${log}`, ...words], { cwd: root }));
                    const left = Array.difference(yield* crashes, before);
                    const read = yield* Effect.result(Effect.flatMap(fs.readFileString(path.join(exported, 'index.json')), Schema.decodeEffect(Report)));
                    const failed = Result.match(read, { onFailure: () => [], onSuccess: ({ tests }) => tests.filter(({ state }) => state !== 'Success') });
                    const failures = [
                        ...(failed.length > 0 ? [new Cause.UnknownError(failed, `${name} automation tests ended without success: ${failed.map(({ fullTestPath, state }) => [fullTestPath, state].join(' ')).join(', ')}`)] : []),
                        ...Array.getFailures([exited, Result.mapError(read, (cause) => new Cause.UnknownError(cause, `${exported} holds no automation test named ${name}`))]),
                    ];
                    yield* failures.length === 0 ? Effect.void : new Cause.UnknownError(failures[0], left.length === 0 ? `${host} logged its ${name} automation run to ${log}` : `${host} logged its ${name} automation run to ${log} and left crash folders ${left.join(', ')}`);
                }),
                { discard: true },
            );
        }
        if (archive !== undefined) {
            const [output, text] = [path.resolve(root, archive), yield* fs.readFileString(plugin)];
            const owned = (yield* globbed(root, [posix.join(escapeGlob(posix.dirname(descriptor)), '**')])).map((file) => path.relative(path.dirname(descriptor), file));
            const listed = yield* Effect.mapError(Schema.decodeEffect(Schema.fromJsonString(Listed))(text), (cause) => new Cause.UnknownError(cause, `${descriptor} lists no Modules`));
            const code = yield* Effect.forEach(
                owned.filter((file) => /\.(?:c|cc|cpp|cxx|h|hh|hpp|hxx|inl|ipp|m|mm|cs)$/u.test(file)),
                (file) => Effect.map(fs.readFileString(path.join(folder, file)), (held) => ({ file: path.join(path.dirname(descriptor), file), text: held })),
            );
            const filter = yield* Schema.decodeEffect(Filter)(owned.includes('Config/FilterPlugin.ini') ? Ini.parse(yield* fs.readFileString(path.join(folder, 'Config', 'FilterPlugin.ini'))) : {});
            yield* fs.remove(output, { recursive: true, force: true });
            yield* fs.makeDirectory(output, { recursive: true });
            yield* Effect.forEach(
                engines,
                Effect.fnUntraced(function* ({ version, platform }) {
                    const stage = yield* fs.makeTempDirectoryScoped();
                    yield* Effect.forEach(Record.keys(packages), (at) => Effect.andThen(fs.copy(path.resolve(root, builds, version, name, at), path.join(stage, name, at)), fs.remove(path.join(stage, name, at, platform, '.gitignore'), { force: true })), { discard: true });
                    yield* copy({ at: folder, names: owned }, path.join(stage, name));
                    yield* fs.writeFileString(path.join(stage, name, path.basename(descriptor)), applyEdits(text, modify(text, ['EngineVersion'], `${version}.0`, {})));
                    const archived = yield* fs.readDirectory(stage, { recursive: true });
                    const findings = check(listed, dependencies, Record.keys(packages), code, archived, filter);
                    yield* findings.length === 0 ? zip({ at: stage, names: archived }, path.join(output, `${name}-${version}.zip`)) : new Cause.UnknownError(findings, `${descriptor} fails the Fab store checks: ${findings.join('; ')}`);
                }),
                { discard: true },
            );
        }
        yield* install(yield* Effect.forEach(users, (at) => Effect.map(locate(at), ({ version, project }) => [path.resolve(root, builds, version, name), path.join(path.dirname(project), 'Plugins', name)] as const)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
