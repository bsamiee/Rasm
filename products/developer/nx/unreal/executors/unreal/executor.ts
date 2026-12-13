import { hash } from 'node:crypto';
import { dirname, extname, join, parse, posix, relative, resolve } from 'node:path';
import { env } from 'node:process';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, PathFilter, Predicate, Record, Result, Schema } from 'effect';
import { Ini } from 'effect/encoding';
import { applyEdits, modify } from 'jsonc-parser';
import { Engine } from '#/engine';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Report = Schema.fromJsonString(Schema.Struct({ tests: Schema.NonEmptyArray(Schema.Struct({ fullTestPath: Schema.String, state: Schema.String })) }));
const Filter = Schema.Struct({ FilterPlugin: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });
const Strings = Schema.Array(Schema.String);

// --- [COMPOSITION] ---------------------------------------------------------------------

const unreal = executor(
    Schema.Struct({
        descriptor: Schema.String.annotate({ description: '.uproject or .uplugin, relative to the workspace root as each other path' }),
        hosts: Strings.annotate({ description: '.uproject files loading the descriptor, their engine associations naming its engines', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        dependencies: Strings.annotate({ description: 'Plug-ins passed to BuildPlugin as -Dependencies', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        arguments: Strings.annotate({ description: 'Build configuration, then UnrealBuildTool arguments, for the editor target of each host, none building no editor', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        databases: Strings.annotate({ description: 'Plug-in folders relative to the .uproject, those outside it receiving a copy of its compile_commands.json, none writing no database', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        package: Schema.optionalKey(Schema.String).annotate({ description: 'Folder BuildPlugin writes a package per engine release into, after each nx.packages project installs via CMake with UNREAL_ENGINE_ROOT set, absent packaging nothing' }),
        report: Schema.optionalKey(Schema.String).annotate({ description: 'Folder receiving the automation report and editor log of each host, absent running no tests' }),
        checkFab: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Validates Fab store packaging rules without writing archives' }),
        archive: Schema.optionalKey(Schema.String).annotate({ description: 'Folder emptied, then receiving a Fab-validated source archive per engine, absent archiving nothing' }),
        builds: Schema.String.annotate({ description: 'Folder of BuildPlugin packages that checks, archives, and installs read', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
        users: Strings.annotate({ description: '.uproject files enabling a plug-in from elsewhere, each receiving the package of its engine', default: [] }).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        engineIdentity: Schema.optionalKey(Schema.String).annotate({ description: 'Graph-stamped digest of engine Build.version and compiler identity for cache keying' }),
    }).annotate({ description: 'Runs Unreal Engine builds, clang database generation, static analysis, Fab checks, automation tests, packaging, and installation across each host engine' }),
    function* ({ descriptor, hosts, dependencies, databases, report, checkFab, archive, builds, users, __unparsed__, ...options }, { root, projectGraph }) {
        const fs = yield* FileSystem.FileSystem;
        const plugin = resolve(root, descriptor);
        const { dir, base, name } = parse(plugin);
        const shell = { cwd: root, stdout: 'inherit', stderr: 'inherit' } as const;
        const text = yield* fs.readFileString(plugin);
        const manifest = yield* Manifest.read(text, descriptor);
        const [editors, skips] = yield* Effect.partition(hosts, (at) => Effect.mapError(Engine.find(resolve(root, at)), (error) => ({ at, project: resolve(root, at), error })));
        yield* Effect.forEach(skips, ({ at, error }) => (editors.length === 0 ? Effect.fail(error) : Console.log(`skipped ${at}: ${error.message}`)), { discard: true });
        const engines = Array.dedupeWith(editors, (one, other) => one.root === other.root);
        yield* Effect.forEach(
            Array.isReadonlyArrayNonEmpty(options.arguments) ? editors : [],
            ({ project, scripts, host }) => run([join(scripts, 'RunUBT.sh'), '-TargetType=Editor', host, `-Project=${project}`, '-WaitMutex', '-NoHotReload', ...options.arguments, ...(databases.length > 0 ? [`-OutputDir=${dir}`] : []), ...(report === undefined ? __unparsed__ : [])], shell),
            { discard: true },
        );
        const beside = databases.filter(Predicate.not(NxWorkspace.isContained)).map((at) => resolve(dir, at));
        yield* Effect.forEach(beside, (at) => Effect.when(fs.copyFile(join(dir, 'compile_commands.json'), join(at, 'compile_commands.json')), fs.exists(at)), { discard: true });
        const packaged = Array.fromNullishOr(options.package);
        const natives = yield* Effect.forEach(
            packaged.flatMap(() => Record.toEntries(manifest.nx.packages)),
            Effect.fnUntraced(function* ([at, { project, configuration = 'unreal' }]) {
                const { data } = yield* Effect.fromNullishOr(projectGraph.nodes[project]).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: project }, descriptor)));
                const searched = NxWorkspace.ancestorsOrSelf(NxWorkspace.normalizeRoot(data.root)).map((folder) => posix.join(folder, 'CMakePresets.json'));
                const tree = posix.dirname(yield* Effect.findFirst(searched, (file) => fs.exists(join(root, file))).pipe(Effect.flatMap(Effect.fromOption(() => NxError.of({ _tag: 'Missing', searched }, data.root)))));
                const destination = resolve(dir, at);
                return yield* NxWorkspace.isContained(relative(dir, destination))
                    ? Effect.succeed({ destination, configuration, tree, installed: posix.relative(tree, data.root) })
                    : Effect.fail(NxError.of({ _tag: 'Refused', detail: `native package destination ${at} escapes the plug-in directory` }, descriptor));
            }),
        );
        yield* Effect.forEach(
            Array.cartesian(packaged, engines),
            Effect.fnUntraced(function* ([output, engine]) {
                const variables = { UNREAL_ENGINE_ROOT: engine.root, CMAKE_SYSTEM_ENVIRONMENT_ID: hash('sha256', [env['CMAKE_SYSTEM_ENVIRONMENT_ID'] ?? '', engine.identity].join('\n')) };
                yield* Effect.forEach(
                    natives,
                    Effect.fnUntraced(function* ({ destination, configuration, tree, installed }) {
                        const [build, staged] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
                        const cmake = { ...shell, cwd: join(root, tree), env: variables };
                        yield* run(['cmake', '--preset', configuration, '-B', build], cmake);
                        yield* run(['cmake', '--build', build, '--preset', configuration], cmake);
                        yield* run(['cmake', '--install', join(build, installed), '--prefix', staged], cmake);
                        yield* fs.writeFileString(join(staged, '.gitignore'), '*\n');
                        yield* install([[staged, join(destination, engine.host)]]);
                    }),
                    { discard: true },
                );
                yield* run([join(engine.scripts, 'RunUAT.sh'), 'BuildPlugin', `-Plugin=${plugin}`, `-Package=${resolve(root, output, engine.version, name)}`, '-StrictIncludes', ...dependencies.map((at) => `-Dependencies=${resolve(root, at)}`), ...__unparsed__], shell);
            }),
            { discard: true },
        );
        yield* Effect.forEach(
            Array.cartesian(editors, Array.fromNullishOr(report)),
            Effect.fnUntraced(function* ([editor, folder]) {
                const host = parse(editor.project).name;
                const reports = resolve(root, folder, host);
                const log = join(reports, `${host}.log`);
                const crashes = Effect.forEach([editor.saved, join(dirname(editor.project), 'Saved')], (at) => fs.glob(posix.join(escapeGlob(at), 'Crashes', '*')), { concurrency: 'unbounded' }).pipe(Effect.map(Array.flatten));
                yield* fs.remove(reports, { recursive: true, force: true });
                const before = yield* crashes;
                const execution = yield* Effect.result(run([join(editor.binaries, 'UnrealEditor-Cmd'), editor.project, `-ExecCmds=Automation RunTests ^${name}.;Quit`, '-nullrhi', '-unattended', '-nosplash', `-ReportExportPath=${reports}`, `-abslog=${log}`, ...__unparsed__], shell));
                const index = yield* fs.readFileString(join(reports, 'index.json')).pipe(Effect.flatMap(Schema.decodeEffect(Report)), Effect.result);
                const failing = Result.match(index, { onFailure: () => [], onSuccess: ({ tests }) => tests.filter(({ state }) => state !== 'Success').map(({ fullTestPath, state }) => `${fullTestPath} ${state}`) });
                const after = yield* crashes;
                yield* Array.isReadonlyArrayNonEmpty(failing) || Result.isFailure(execution) || Result.isFailure(index)
                    ? Effect.fail(NxError.of({ _tag: 'Refused', detail: `automation failed (${log})`, ...(Array.isReadonlyArrayNonEmpty(failing) && { findings: failing }) }, host, [...Array.getFailures([execution, index]), ...Array.difference(after, before)]))
                    : Effect.void;
            }),
            { discard: true },
        );
        const archives = yield* checkFab === true || archive !== undefined
            ? Effect.gen(function* () {
                  const at = posix.dirname(descriptor);
                  const sources = (yield* Effect.tryPromise({ try: () => globWithWorkspaceContext(root, [posix.join(escapeGlob(at), '**')]), catch: NxError.from({ _tag: 'Unavailable' }, descriptor) })).map((file) => posix.relative(at, file));
                  const uncopyrighted = yield* Effect.filter(
                      sources.filter((file) => /\.(?:c|cc|cpp|cxx|h|hh|hpp|hxx|inl|ipp|m|mm|cs)$/u.test(file)),
                      (file) => Effect.map(fs.readFileString(join(dir, file)), (content) => !/^\/\/ Copyright (?!.*Epic Games)(?=.*\b\d{4}\b)/u.test(content)),
                      { concurrency: 'unbounded' },
                  );
                  const { FilterPlugin } = yield* Schema.decodeEffect(Filter)(sources.includes('Config/FilterPlugin.ini') ? Ini.parse(yield* fs.readFileString(join(dir, 'Config', 'FilterPlugin.ini'))) : {});
                  const folders = Record.keys(manifest.nx.packages).map(normalizePath);
                  const place = (from: string, within = '') => Array.map((file: string) => [posix.join(name, normalizePath(within), normalizePath(file)), join(from, within, file)] as const);
                  const stated = [
                      ...(manifest.Modules.length > 0 ? [] : ['it declares no C++ module (Fab 4.3.6.1.c)']),
                      ...manifest.Modules.filter(({ PlatformAllowList, PlatformDenyList }) => PlatformAllowList === undefined && PlatformDenyList === undefined).map(({ Name }) => `module ${Name} lists no platforms (Fab 4.3.6.b)`),
                      ...(manifest.FabURL === undefined ? ['it states no FabURL (Fab 4.3.6.c)'] : []),
                      ...dependencies.map((dependency) => `it depends on workspace plug-in ${dependency}, where Fab takes engine plug-ins only (Fab 4.3.6.d)`),
                      ...uncopyrighted.map((file) => `${posix.join(at, file)} opens with no // Copyright line naming its publisher and a year other than Epic Games (Fab 4.3.6.1.b)`),
                      ...folders.filter((folder) => !NxWorkspace.isContained(posix.relative('Source/ThirdParty', folder))).map((folder) => `installed package folder ${folder} sits outside Source/ThirdParty/ (Fab 4.3.7.3.d)`),
                  ];
                  return yield* Effect.forEach(
                      engines,
                      Effect.fnUntraced(function* ({ version, host }) {
                          const written = join(yield* fs.makeTempDirectoryScoped(), base);
                          const packaging = resolve(root, builds, version, name);
                          yield* fs.writeFileString(written, applyEdits(text, modify(text, ['EngineVersion'], `${version}.0`, {})));
                          const libraries = yield* Effect.forEach(folders, (within) => Effect.map(fs.glob(PathFilter.select(['**', PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })], { dot: true }), { root: join(packaging, within) }), place(packaging, within)), {
                              concurrency: 'unbounded',
                          });
                          const ignored = new Set(folders.map((within) => posix.join(name, within, host, '.gitignore')));
                          const entries = new Map([...libraries.flat(), ...place(dir)(sources), [posix.join(name, base), written] as const].filter(([file]) => !ignored.has(file)));
                          const archived = [...entries.keys()];
                          const segments = archived.map((file) => file.split('/'));
                          return yield* Array.match(
                              [
                                  ...stated,
                                  ...archived.filter((file) => /\.(?:exe|msi)$/iu.test(file)).map((file) => `${file} is an .exe or .msi (Fab 4.3.6.1.e)`),
                                  ...Array.dedupe(segments.filter(([, folder, nested]) => !(folder === 'Source' && nested === 'ThirdParty')).flat())
                                      .filter((segment) => !/^\w+(?:\.\w+)*$/u.test(segment))
                                      .map((segment) => `${segment} holds a character other than an English letter, digit, or underscore (Fab 4.3.7.1.c)`),
                                  ...archived.filter((file) => /^[^/]+\/(?:Binaries|Build|Intermediate|Saved)\//u.test(file)).map((file) => `${file} is build output (Fab 4.3.7.3.a)`),
                                  ...Array.dedupe(segments.flatMap((segment) => segment.slice(1, -1).slice(0, 1)))
                                      .filter((folder) => !(['Config', 'Content', 'Resources', 'Source'].includes(folder) || Record.has(FilterPlugin, `/${folder}/...`)))
                                      .map((folder) => `${folder} is no Config, Content, Resources, or Source folder and Config/FilterPlugin.ini lists no /${folder}/... (Fab 4.3.7.3.b)`),
                                  ...archived.filter(({ length }) => length > 170).map((file) => `${file} has path length ${file.length}, past 170 (Fab 4.3.7.3.c)`),
                              ],
                              { onEmpty: () => Effect.succeed({ version, entries: [...entries].filter(([file]) => extname(file) !== '.map') }), onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', findings }, descriptor)) },
                          );
                      }),
                  );
              })
            : Effect.sync(Array.empty);
        yield* Effect.forEach(
            Array.fromNullishOr(archive).map((within) => resolve(root, within)),
            Effect.fnUntraced(function* (folder) {
                yield* fs.remove(folder, { recursive: true, force: true });
                yield* fs.makeDirectory(folder, { recursive: true });
                yield* Effect.forEach(archives, ({ version, entries }) => ZipArchive.write(join(folder, `${name}-${version}.zip`), entries), { concurrency: 'unbounded', discard: true });
            }),
            { discard: true },
        );
        yield* install(
            yield* Effect.forEach(
                users.map((at) => resolve(root, at)).filter((project) => !skips.some((skip) => skip.project === project)),
                Effect.fnUntraced(function* (project) {
                    const { version } = editors.find((editor) => editor.project === project) ?? (yield* Engine.find(project));
                    return [resolve(root, builds, version, name), join(dirname(project), 'Plugins', name)] as const;
                }),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { unreal };
