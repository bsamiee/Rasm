import { hash } from 'node:crypto';
import { dirname, join, parse, posix, resolve } from 'node:path';
import { env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob } from '@nx/devkit';
import { createTaskId, globWithWorkspaceContext, quoteShellArg } from '@nx/devkit/internal';
import { install } from '@rasm/nx/install';
import { executor, spawn } from '@rasm/nx/runtime';
import { Array, Cause, Console, Effect, FileSystem, Glob, Predicate, Record, Result, Schema } from 'effect';
import { Ini } from 'effect/encoding';
import { applyEdits, modify } from 'jsonc-parser';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { findEngine } from '#/engine';
import { route, zip } from '#/host-packages';

// --- [MODELS] --------------------------------------------------------------------------

const Report = Schema.fromJsonString(Schema.Struct({ tests: Schema.NonEmptyArray(Schema.Struct({ fullTestPath: Schema.String, state: Schema.String })) }));
const Platforms = Schema.String.pipe(Schema.Array, Schema.optionalKey);
const Manifest = Schema.fromJsonString(Schema.Struct({ FabURL: Schema.optionalKey(Schema.String), Modules: Schema.Array(Schema.Struct({ Name: Schema.String, PlatformAllowList: Platforms, PlatformDenyList: Platforms })) }));
const Filter = Schema.Struct({ FilterPlugin: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const check = ({ FabURL, Modules }: typeof Manifest.Type, dependencies: readonly string[], packages: readonly string[], code: readonly { readonly file: string; readonly text: string }[], archived: readonly string[], { FilterPlugin }: typeof Filter.Type) => {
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
        ...packages.filter((folder) => !isContainedRelativePath(posix.relative('Source/ThirdParty', folder))).map((folder) => `installed package folder ${folder} sits outside Source/ThirdParty/ (Fab 4.3.7.3.d)`),
    ];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        descriptor: Schema.String.annotate({ description: '.uproject or .uplugin, relative to the workspace root as each other path' }),
        hosts: Schema.Array(Schema.String).annotate({ description: '.uproject files loading the descriptor, their engine associations naming its engines', default: [] }),
        dependencies: Schema.Array(Schema.String).annotate({ description: 'Plug-ins passed to BuildPlugin as -Dependencies', default: [] }),
        arguments: Schema.Array(Schema.String).annotate({ description: 'Build configuration, then UnrealBuildTool arguments, for the editor target of each host, none building no editor', default: [] }),
        databases: Schema.Array(Schema.String).annotate({ description: 'Plug-in folders relative to the .uproject, those outside it receiving a copy of its compile_commands.json, none writing no database', default: [] }),
        package: Schema.optionalKey(Schema.String).annotate({ description: 'Folder BuildPlugin writes a package per engine release into, after each nx.packages target installs with UNREAL_ENGINE_ROOT set, absent packaging nothing' }),
        report: Schema.optionalKey(Schema.String).annotate({ description: 'Folder receiving the automation report and editor log of each host, absent running no tests' }),
        archive: Schema.optionalKey(Schema.String).annotate({ description: 'Folder emptied, then receiving a source archive per engine, absent archiving nothing' }),
        builds: Schema.String.annotate({ description: 'Folder of BuildPlugin packages that archives and installs read', default: '.' }),
        users: Schema.Array(Schema.String).annotate({ description: '.uproject files enabling a plug-in from elsewhere, each receiving the package of its engine', default: [] }),
    }).annotate({ description: 'Runs each operation its options state, skipping a host without its engine where another has one' }),
    function* ({ descriptor, hosts, dependencies, arguments: configuration, databases, package: output, report, archive, builds, users, __unparsed__: words }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const plugin = resolve(root, descriptor);
        const { dir: folder, base, name } = parse(plugin);
        const text = yield* fs.readFileString(plugin);
        const { packages = {} } = yield* Effect.flatMap(route(text, descriptor), Effect.fromOption);
        const [editors, skips] = yield* Effect.partition(hosts, (at) => Effect.mapError(findEngine(resolve(root, at)), (error) => ({ at, error })));
        yield* Effect.forEach(skips, ({ at, error }) => (editors.length === 0 ? Effect.fail(error) : Console.log(`skipped ${at}: ${error.message}`)), { discard: true });
        const engines = Array.dedupeWith(editors, (one, other) => one.root === other.root);
        if (configuration.length > 0) {
            const flags = ['-WaitMutex', '-NoHotReload', ...configuration, ...(databases.length > 0 ? [`-OutputDir=${folder}`] : []), ...(report === undefined ? words : [])];
            yield* Effect.forEach(editors, ({ project, scripts, platform }) => spawn([join(scripts, 'RunUBT.sh'), '-TargetType=Editor', platform, `-Project=${project}`, ...flags], { cwd: root }), { discard: true });
        }
        const beside = yield* Effect.filter(
            databases.filter(Predicate.not(isContainedRelativePath)).map((at) => resolve(folder, at)),
            (at) => fs.exists(at),
        );
        yield* Effect.forEach(beside, (at) => fs.copyFile(join(folder, 'compile_commands.json'), join(at, 'compile_commands.json')), { discard: true });
        if (output !== undefined) {
            yield* Effect.forEach(
                engines,
                Effect.fnUntraced(function* (engine) {
                    const variables = { UNREAL_ENGINE_ROOT: engine.root, CMAKE_SYSTEM_ENVIRONMENT_ID: hash('sha256', [env['CMAKE_SYSTEM_ENVIRONMENT_ID'] ?? '', yield* engine.identity].join('\n')) };
                    const nx = (args: readonly string[]) => spawn([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx.js')), ...args], { cwd: root, env: variables, stdout: 'inherit', stderr: 'inherit' });
                    yield* Effect.forEach(
                        Record.toEntries(packages),
                        Effect.fnUntraced(function* ([at, { project, target, configuration: variant }]) {
                            const prefix = join(folder, at, engine.platform);
                            yield* fs.remove(prefix, { recursive: true, force: true });
                            yield* nx(['run-many', '--targets=configure--cmake', ...(variant === undefined ? [] : [`--configuration=${variant}`])]);
                            yield* nx(['run', createTaskId(project, target, variant), `--args=--prefix ${quoteShellArg(prefix)}`]);
                            yield* fs.writeFileString(join(prefix, '.gitignore'), '*\n');
                        }),
                        { discard: true },
                    );
                    yield* spawn([join(engine.scripts, 'RunUAT.sh'), 'BuildPlugin', `-Plugin=${plugin}`, `-Package=${resolve(root, output, engine.version, name)}`, '-StrictIncludes', ...dependencies.map((at) => `-Dependencies=${resolve(root, at)}`), ...words], { cwd: root });
                }),
                { discard: true },
            );
        }
        if (report !== undefined) {
            yield* Effect.forEach(
                editors,
                Effect.fnUntraced(function* ({ project, saved, binaries }) {
                    const host = parse(project).name;
                    const reportFolder = resolve(root, report, host);
                    const log = join(reportFolder, `${host}.log`);
                    const crashes = Effect.map(
                        Effect.forEach([saved, join(dirname(project), 'Saved')], (at) => fs.glob(join(Glob.escape(at), 'Crashes', '*'))),
                        Array.flatten,
                    );
                    yield* fs.remove(reportFolder, { recursive: true, force: true });
                    const before = yield* crashes;
                    const run = yield* Effect.result(spawn([join(binaries, 'UnrealEditor-Cmd'), project, `-ExecCmds=Automation RunTests ^${name}.;Quit`, '-nullrhi', '-unattended', '-nosplash', `-ReportExportPath=${reportFolder}`, `-abslog=${log}`, ...words], { cwd: root }));
                    const crashFolders = Array.difference(yield* crashes, before);
                    const tests = yield* fs.readFileString(join(reportFolder, 'index.json')).pipe(Effect.flatMap(Schema.decodeEffect(Report)), Effect.result);
                    const unsuccessful = Result.match(tests, { onFailure: () => [], onSuccess: (index) => index.tests.filter(({ state }) => state !== 'Success') });
                    const failures = [
                        ...(unsuccessful.length > 0 ? [new Cause.UnknownError(unsuccessful, `${name} automation tests ended without success: ${unsuccessful.map(({ fullTestPath, state }) => [fullTestPath, state].join(' ')).join(', ')}`)] : []),
                        ...Array.getFailures([run, Result.mapError(tests, (cause) => new Cause.UnknownError(cause, `${reportFolder} holds no automation test named ${name}`))]),
                    ];
                    yield* failures.length === 0 ? Effect.void : new Cause.UnknownError(failures[0], crashFolders.length === 0 ? `${host} automation log: ${log}` : `${host} automation log: ${log}\ncrash folders: ${crashFolders.join(', ')}`);
                }),
                { discard: true },
            );
        }
        if (archive !== undefined) {
            const sources = (yield* Effect.promise(() => globWithWorkspaceContext(root, [posix.join(escapeGlob(posix.dirname(descriptor)), '**')]))).map((file) => posix.relative(posix.dirname(descriptor), file));
            const code = yield* Effect.forEach(
                sources.filter((file) => /\.(?:c|cc|cpp|cxx|h|hh|hpp|hxx|inl|ipp|m|mm|cs)$/u.test(file)),
                (file) => Effect.map(fs.readFileString(join(folder, file)), (read) => ({ file: posix.join(posix.dirname(descriptor), file), text: read })),
            );
            const manifest = yield* Effect.mapError(Schema.decodeEffect(Manifest)(text), (cause) => new Cause.UnknownError(cause, `${descriptor} lists no Modules`));
            const filter = yield* Schema.decodeEffect(Filter)(sources.includes('Config/FilterPlugin.ini') ? Ini.parse(yield* fs.readFileString(join(folder, 'Config', 'FilterPlugin.ini'))) : {});
            const place = (from: string, at = '') => Array.map((file: string) => [posix.join(name, at, file), join(from, at, file)] as const);
            yield* fs.remove(resolve(root, archive), { recursive: true, force: true });
            yield* fs.makeDirectory(resolve(root, archive), { recursive: true });
            yield* Effect.forEach(
                engines,
                Effect.fnUntraced(function* ({ version, platform }) {
                    const [manifestFile, packaging] = [join(yield* fs.makeTempDirectoryScoped(), base), resolve(root, builds, version, name)];
                    yield* fs.writeFileString(manifestFile, applyEdits(text, modify(text, ['EngineVersion'], `${version}.0`, {})));
                    const libraries = yield* Effect.forEach(Record.keys(packages), (at) => Effect.map(fs.readDirectory(join(packaging, at), { recursive: true }), place(packaging, at)));
                    const ignoreFiles = new Set(Record.keys(packages).map((at) => posix.join(name, at, platform, '.gitignore')));
                    const entries = new Map([...libraries.flat().filter(([file]) => !ignoreFiles.has(file)), ...place(folder)(sources), [posix.join(name, base), manifestFile]]);
                    const findings = check(manifest, dependencies, Record.keys(packages), code, [...entries.keys()], filter);
                    yield* findings.length === 0 ? zip({ entries: [...entries] }, resolve(root, archive, `${name}-${version}.zip`)) : new Cause.UnknownError(findings, `${descriptor} fails Fab store checks:\n${findings.join('\n')}`);
                }),
                { discard: true },
            );
        }
        yield* install(yield* Effect.forEach(users, (at) => Effect.map(findEngine(resolve(root, at)), ({ version, project }) => [resolve(root, builds, version, name), join(dirname(project), 'Plugins', name)] as const)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
