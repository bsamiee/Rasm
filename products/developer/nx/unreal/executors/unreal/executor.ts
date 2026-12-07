import { hash } from 'node:crypto';
import { constants, createReadStream, createWriteStream } from 'node:fs';
import { dirname, extname, join, parse, posix, resolve } from 'node:path';
import { env } from 'node:process';
import { pipeline } from 'node:stream/promises';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { install } from '@rasm/nx/install';
import { paths } from '@rasm/nx/paths';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Option, Order, PathFilter, Predicate, Record, Result, Schema } from 'effect';
import { Ini } from 'effect/encoding';
import { applyEdits, modify } from 'jsonc-parser';
import { Engine } from '#/engine';
import { UnrealError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PERMISSION_MASK = constants.S_IRWXU | constants.S_IRWXG | constants.S_IRWXO;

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
    function* (options, { root, projectGraph }) {
        const { descriptor, hosts, dependencies, databases, report, checkFab, archive, builds, users, __unparsed__ } = options;
        const fs = yield* FileSystem.FileSystem;
        const plugin = resolve(root, descriptor);
        const { dir, base, name } = parse(plugin);
        const text = yield* fs.readFileString(plugin);
        const manifest = yield* Manifest.read(text, descriptor);
        const [editors, skips] = yield* Effect.partition(hosts, (at) => Effect.mapError(Engine.find(resolve(root, at)), (error) => ({ at, error })));
        yield* Effect.forEach(skips, ({ at, error }) => (editors.length === 0 ? Effect.fail(error) : Console.log(`skipped ${at}: ${error.message}`)), { discard: true });
        const engines = Array.dedupeWith(editors, (one, other) => one.root === other.root);
        yield* Effect.when(
            Effect.forEach(
                editors,
                ({ project, scripts, host }) =>
                    run([join(scripts, 'RunUBT.sh'), '-TargetType=Editor', host, `-Project=${project}`, '-WaitMutex', '-NoHotReload', ...options.arguments, ...(databases.length > 0 ? [`-OutputDir=${dir}`] : []), ...(report === undefined ? __unparsed__ : [])], { cwd: root, stdout: 'inherit', stderr: 'inherit' }),
                { discard: true },
            ),
            Effect.succeed(Array.isReadonlyArrayNonEmpty(options.arguments)),
        );
        const beside = yield* Effect.filter(
            databases.filter(Predicate.not(paths.isContained)).map((at) => resolve(dir, at)),
            (at) => fs.exists(at),
            { concurrency: 'unbounded' },
        );
        yield* Effect.forEach(beside, (at) => fs.copyFile(join(dir, 'compile_commands.json'), join(at, 'compile_commands.json')), { discard: true });
        yield* Option.fromUndefinedOr(options.package).pipe(
            Option.map(
                Effect.fnUntraced(function* (output) {
                    const natives = yield* Effect.forEach(
                        Record.toEntries(manifest.nx.packages),
                        Effect.fnUntraced(function* ([at, { project, configuration = 'unreal' }]) {
                            const { data } = yield* Effect.fromNullishOr(projectGraph.nodes[project]).pipe(Effect.mapError(UnrealError.of({ _tag: 'UnknownProject', project }, descriptor)));
                            const searched = paths.ancestors(posix.join(paths.normalizeRoot(data.root), 'CMakePresets.json')).map((folder) => posix.join(folder, 'CMakePresets.json'));
                            const tree = posix.dirname(
                                yield* Effect.findFirst(searched, (file) => fs.exists(join(root, file))).pipe(
                                    Effect.flatMap(Effect.fromOption),
                                    Effect.catchTag('NoSuchElementError', () => UnrealError.of({ _tag: 'Missing', searched }, data.root)()),
                                ),
                            );
                            return { at, configuration, tree, installed: posix.relative(tree, data.root) };
                        }),
                    );
                    yield* Effect.forEach(
                        engines,
                        Effect.fnUntraced(function* (engine) {
                            const variables = { UNREAL_ENGINE_ROOT: engine.root, CMAKE_SYSTEM_ENVIRONMENT_ID: hash('sha256', [env['CMAKE_SYSTEM_ENVIRONMENT_ID'] ?? '', engine.identity].join('\n')) };
                            yield* Effect.forEach(
                                natives,
                                Effect.fnUntraced(function* ({ at, configuration, tree, installed }) {
                                    const [prefix, build, cwd] = [join(dir, at, engine.host), yield* fs.makeTempDirectoryScoped(), join(root, tree)];
                                    yield* fs.remove(prefix, { recursive: true, force: true });
                                    yield* run(['cmake', '--preset', configuration, '-B', build], { cwd, env: variables, stdout: 'inherit', stderr: 'inherit' });
                                    yield* run(['cmake', '--build', build, '--preset', configuration], { cwd, env: variables, stdout: 'inherit', stderr: 'inherit' });
                                    yield* run(['cmake', '--install', join(build, installed), '--prefix', prefix], { cwd, env: variables, stdout: 'inherit', stderr: 'inherit' });
                                    yield* fs.makeDirectory(prefix, { recursive: true });
                                    yield* fs.writeFileString(join(prefix, '.gitignore'), '*\n');
                                }),
                                { discard: true },
                            );
                            yield* run([join(engine.scripts, 'RunUAT.sh'), 'BuildPlugin', `-Plugin=${plugin}`, `-Package=${resolve(root, output, engine.version, name)}`, '-StrictIncludes', ...dependencies.map((at) => `-Dependencies=${resolve(root, at)}`), ...__unparsed__], {
                                cwd: root,
                                stdout: 'inherit',
                                stderr: 'inherit',
                            });
                        }),
                        { discard: true },
                    );
                }),
            ),
            Effect.transposeOption,
        );
        yield* Option.fromUndefinedOr(report).pipe(
            Option.map((folder) =>
                Effect.forEach(
                    editors,
                    Effect.fnUntraced(function* ({ project, saved, binaries }) {
                        const host = parse(project).name;
                        const [reports, crashes] = [
                            resolve(root, folder, host),
                            Effect.map(
                                Effect.forEach([saved, join(dirname(project), 'Saved')], (at) => fs.glob(posix.join(escapeGlob(at), 'Crashes', '*')), { concurrency: 'unbounded' }),
                                Array.flatten,
                            ),
                        ];
                        const log = join(reports, `${host}.log`);
                        yield* fs.remove(reports, { recursive: true, force: true });
                        const before = yield* crashes;
                        const execution = yield* Effect.result(
                            run([join(binaries, 'UnrealEditor-Cmd'), project, `-ExecCmds=Automation RunTests ^${name}.;Quit`, '-nullrhi', '-unattended', '-nosplash', `-ReportExportPath=${reports}`, `-abslog=${log}`, ...__unparsed__], { cwd: root, stdout: 'inherit', stderr: 'inherit' }),
                        );
                        const index = yield* fs.readFileString(join(reports, 'index.json')).pipe(Effect.flatMap(Schema.decodeEffect(Report)), Effect.result);
                        const failing = Result.match(index, { onFailure: () => [], onSuccess: ({ tests }) => tests.filter(({ state }) => state !== 'Success').map(({ fullTestPath, state }) => `${fullTestPath} ${state}`) });
                        yield* Effect.filterOrFail(
                            crashes,
                            () => failing.length === 0 && Result.isSuccess(execution) && Result.isSuccess(index),
                            (after) => UnrealError.of({ _tag: 'AutomationFailed', tests: failing, log, crashes: Array.difference(after, before) }, host)(Array.getFailures([execution, index])),
                        );
                    }),
                    { discard: true },
                ),
            ),
            Effect.transposeOption,
        );
        const evaluated = yield* Effect.when(
            Effect.gen(function* () {
                const at = posix.dirname(descriptor);
                const sources = (yield* Effect.tryPromise({ try: () => globWithWorkspaceContext(root, [posix.join(escapeGlob(at), '**')]), catch: UnrealError.of({ _tag: 'Unavailable' }, descriptor) })).map((file) => posix.relative(at, file));
                const uncopyrighted = yield* Effect.filter(
                    sources.filter((file) => /\.(?:c|cc|cpp|cxx|h|hh|hpp|hxx|inl|ipp|m|mm|cs)$/u.test(file)),
                    (file) => Effect.map(fs.readFileString(join(dir, file)), (content) => !/^\/\/ Copyright (?!.*Epic Games)(?=.*\b\d{4}\b)/u.test(content)),
                    { concurrency: 'unbounded' },
                );
                const { FilterPlugin } = yield* Schema.decodeEffect(Filter)(sources.includes('Config/FilterPlugin.ini') ? Ini.parse(yield* fs.readFileString(join(dir, 'Config', 'FilterPlugin.ini'))) : {});
                const formatting = { formattingOptions: versionActions.detectJsonFormatting(text) };
                const folders = Record.keys(manifest.nx.packages).map(normalizePath);
                const place = (from: string, within = '') => Array.map((file: string) => [posix.join(name, normalizePath(within), normalizePath(file)), join(from, within, file)] as const);
                const stated = [
                    ...(manifest.Modules.length > 0 ? [] : ['it declares no C++ module (Fab 4.3.6.1.c)']),
                    ...manifest.Modules.filter(({ PlatformAllowList, PlatformDenyList }) => PlatformAllowList === undefined && PlatformDenyList === undefined).map(({ Name }) => `module ${Name} lists no platforms (Fab 4.3.6.b)`),
                    ...(manifest.FabURL === undefined ? ['it states no FabURL (Fab 4.3.6.c)'] : []),
                    ...dependencies.map((dependency) => `it depends on workspace plug-in ${dependency}, where Fab takes engine plug-ins alone (Fab 4.3.6.d)`),
                    ...uncopyrighted.map((file) => `${posix.join(at, file)} opens with no // Copyright line naming its publisher and a year other than Epic Games (Fab 4.3.6.1.b)`),
                    ...folders.filter((folder) => !paths.isContained(posix.relative('Source/ThirdParty', folder))).map((folder) => `installed package folder ${folder} sits outside Source/ThirdParty/ (Fab 4.3.7.3.d)`),
                ];
                return yield* Effect.forEach(
                    engines,
                    Effect.fnUntraced(function* ({ version, host }) {
                        const [written, packaging] = [join(yield* fs.makeTempDirectoryScoped(), base), resolve(root, builds, version, name)];
                        yield* fs.writeFileString(written, applyEdits(text, modify(text, ['EngineVersion'], `${version}.0`, formatting)));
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
                            { onEmpty: () => Effect.succeed({ version, entries: [...entries] }), onNonEmpty: (findings) => Effect.fail(UnrealError.of({ _tag: 'Refused', findings }, descriptor)()) },
                        );
                    }),
                );
            }),
            Effect.succeed(checkFab === true || archive !== undefined),
        );
        yield* Option.all([Option.fromUndefinedOr(archive), evaluated]).pipe(
            Option.map(
                Effect.fnUntraced(function* ([within, archives]) {
                    const folder = resolve(root, within);
                    yield* fs.remove(folder, { recursive: true, force: true });
                    yield* fs.makeDirectory(folder, { recursive: true });
                    yield* Effect.forEach(
                        archives,
                        Effect.fnUntraced(function* ({ version, entries }) {
                            const zip = join(folder, `${name}-${version}.zip`);
                            const listed = Array.sortWith(entries, ([file]) => file, Order.String).filter(([file]) => extname(file) !== '.map');
                            const members = Array.zipWith(listed, yield* Effect.forEach(listed, ([, at]) => fs.stat(at), { concurrency: 'unbounded' }), ([file, at], { type, mode }) => ({ file, at, type, mode: mode & PERMISSION_MASK })).filter(({ type }) => type === 'File');
                            yield* Effect.tryPromise({
                                try: () => pipeline(createZipArchive(members.values().map(({ file, at, mode }) => ZipEntry.createStream(file, createReadStream(at), { mode }))), createWriteStream(zip)),
                                catch: UnrealError.of({ _tag: 'Unavailable' }, zip),
                            });
                        }),
                        { concurrency: 'unbounded', discard: true },
                    );
                }),
            ),
            Effect.transposeOption,
        );
        const known = new Map(editors.map((editor) => [editor.project, editor] as const));
        const skipped = new Set(skips.map(({ at }) => resolve(root, at)));
        yield* install(
            yield* Effect.forEach(
                users.map((at) => resolve(root, at)).filter((project) => !skipped.has(project)),
                (project) => Effect.map(Option.fromUndefinedOr(known.get(project)).pipe(Option.match({ onNone: () => Engine.find(project), onSome: Effect.succeed })), ({ version }) => [resolve(root, builds, version, name), join(dirname(project), 'Plugins', name)] as const),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { unreal };
