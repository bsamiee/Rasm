import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getEnvPathsForTask, getGraphTimeDotEnvForTask, getServerAddress } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cache, Effect, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { matchGlobPaths } from 'nx/src/native';

// --- [TYPES] ---------------------------------------------------------------------------

const Exports = Schema.Struct({ exports: Schema.Unknown });
const Input = Schema.declare((input): input is NonNullable<TargetConfiguration['inputs']>[number] => Predicate.isString(input) || Predicate.isObject(input));
const Env = Schema.Struct(Struct.Record(['files', 'prefixes', 'keys'], Schema.Array(Schema.String)));
const Reply = Schema.Struct({
    ...Struct.Record(['indexHtml', 'root', 'previewRoot'], Schema.String),
    ...Struct.Record(['cacheDirs', 'outputs', 'folders', 'tsconfigs'], Schema.Array(Schema.String)),
    ...Struct.Record(['library', 'buildable', 'hasServer'], Schema.Boolean),
    servers: Schema.Record(Schema.Literals(['serve', 'preview']), Schema.Struct({ port: Schema.Int, host: Schema.optionalKey(Schema.String), readySignal: Schema.Boolean })),
    inputs: Schema.Array(Input),
    environments: Schema.NonEmptyArray(Env),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const entriesOf = (exports: unknown): readonly string[] => (Predicate.isObjectOrArray(exports) ? Object.entries(exports).flatMap(([condition, target]) => (/^types(?:@|$)/v.test(condition) ? [] : entriesOf(target))) : [exports].filter(Predicate.isString));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: Plugin.configFile('vite'),
    technology: 'vite',
    options: Schema.Struct({ outputPath: Schema.optionalKey(Schema.NonEmptyString) }),
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot, commands, targetName, isProject, namedInput, readJson, readProjectSettings, relativize, resolveOutput, glob, codegenModuleAt, codegen } = context;
        const relativeWithin = (path: string) => Option.liftPredicate(relativize(path), NxWorkspace.isContained);
        const ownedPaths = (paths: readonly string[]) => Array.dedupe(paths.map(relativize)).filter((path) => path !== '.' && NxWorkspace.isContained(path));
        const packages = yield* Cache.make({
            capacity: Infinity,
            lookup: Effect.fnUntraced(function* (root: string) {
                const entries = Option.match(readJson(posix.join(root, 'package.json'), Exports), { onNone: Array.empty<string>, onSome: ({ exports }) => entriesOf(exports) }).map((entry) => {
                    const pattern = posix.join(escapeGlob(root), entry.split('*').map(escapeGlob).join('*'));
                    return { path: posix.join(root, entry), pattern };
                });
                const listings = Array.match(entries, { onEmpty: () => [], onNonEmpty: (entryPaths) => [`{${entryPaths.map(Struct.get('pattern')).join(',')}}`] });
                const trackedFiles = (yield* glob(listings)).flat();
                const missing = entries.filter(({ pattern }) => !matchGlobPaths([pattern], trackedFiles).includes(true));
                const generators = yield* Effect.forEach(missing.length > 0 ? Option.toArray(codegenModuleAt(root)) : [], (generator) => codegen({ root, ...generator }));
                const generatedPaths = new Set(generators.flatMap(({ row }) => row.target.outputs ?? []).map((output) => resolveOutput(output, root)));
                return { root, needsBuild: entries.length === 0 || missing.some(({ path }) => !NxWorkspace.ancestorsOrSelf(path).some((folder) => generatedPaths.has(folder))), listings, sources: generators.flatMap(Struct.get('sources')) };
            }),
        });
        return (file: string) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            return isProject(root)
                ? Effect.gen(function* () {
                      const outDir = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, root));
                      const { platforms, implicitDependencies, ...sections } = readProjectSettings(root);
                      const build = targetName('build');
                      const serve = targetName('serve');
                      const environment = { build: getGraphTimeDotEnvForTask(root, build), serve: getGraphTimeDotEnvForTask(root, serve) };
                      const { evaluated, ...config } = yield* Plugin.config({
                          context,
                          file,
                          module: import.meta.resolve('#/resolve-config'),
                          reply: Reply,
                          specifiers: ['vite'],
                          task: { environment, ...(outDir !== undefined && { outDir: join(workspaceRoot, outDir) }) },
                          codegen: targetName('codegen'),
                          typescript: ({ folders, tsconfigs }) => ({ folders: Array.dedupe(folders.map(relativize)), tsconfigs }),
                      });
                      const { workspace } = Plugin.imports({ workspaceRoot, file, files: evaluated.loaded, specifiers: NxWorkspace.dependencyNames(sections) });
                      const linkedPackages = yield* Effect.forEach(
                          workspace.filter((dependency) => dependency.root !== root && isProject(dependency.root)),
                          (dependency) => Cache.get(packages, dependency.root),
                          { concurrency: 'unbounded' },
                      );
                      const prerequisites = [...implicitDependencies, ...linkedPackages.filter(Struct.get('needsBuild')).map((dependency) => NxWorkspace.projectSelector(dependency.root))];
                      const prerequisiteDeps = prerequisites.length > 0 ? [{ projects: prerequisites, target: build }] : [];
                      const outDirArgs = (basedir: string) => (outDir === undefined ? [] : ['--outDir', posix.relative(relativize(basedir), outDir) || '.']);
                      const [{ files, keys }] = evaluated.environments;
                      const folders = ownedPaths(evaluated.outputs);
                      const caches = ownedPaths(evaluated.cacheDirs);
                      const targets = [
                          ...(evaluated.buildable
                              ? [
                                    {
                                        verb: 'build',
                                        platforms,
                                        target: {
                                            executor: context.nxExecutor('run'),
                                            options: { cwd: root, commands: [['vite', 'build', '--configLoader', 'native', ...outDirArgs(evaluated.root), ...(outDir === undefined ? [] : ['--emptyOutDir'])]] },
                                            dependsOn: [...config.dependsOn, ...prerequisiteDeps],
                                            cache: true,
                                            inputs: [
                                                namedInput(root),
                                                ...config.inputs,
                                                ...files
                                                    .filter(existsSync)
                                                    .flatMap((envFile) => Option.toArray(relativeWithin(envFile)))
                                                    .map((envFile) => ({ fileset: NxWorkspace.fileset(envFile), includeIgnored: true })),
                                                ...keys.toSorted().map((env) => ({ env })),
                                                { env: 'NODE_ENV' },
                                                ...evaluated.inputs,
                                            ],
                                            outputs: folders.filter((folder) => Array.isReadonlyArrayEmpty(Array.intersection(folders, NxWorkspace.ancestors(folder)))).map((folder) => NxWorkspace.fileset(folder)),
                                            metadata: { description: 'Bundles every environment of the project with Vite', help: Plugin.help(`${commands().exec} vite build --help`, '--mode', 'production') },
                                        } satisfies TargetConfiguration,
                                    },
                                ]
                              : []),
                          ...Record.collect({ serve: { words: ['vite'], flags: [], after: prerequisiteDeps }, preview: { words: ['vite', 'preview'], flags: outDirArgs(evaluated.previewRoot), after: [build] } }, (verb, { words, flags, after }) => {
                              const { port, host, readySignal } = evaluated.servers[verb];
                              const address = getServerAddress(port, host);
                              const target = {
                                  executor: 'nx:run-commands',
                                  options: { cwd: root, command: [...words, '--configLoader', 'native', ...flags] },
                                  dependsOn: [...config.dependsOn, ...after],
                                  continuous: true,
                                  readyWhen: readySignal ? { signal: true } : { port: `{options.port ?? ${address?.port ?? 0}}`, ...UndefinedOr.map(address?.host, (hostname) => ({ host: `{options.host ?? ${hostname}}` })) },
                                  metadata: { help: Plugin.help(`${commands().exec} ${words.join(' ')} --help`, '--port', '<port>') },
                              } satisfies TargetConfiguration;
                              return evaluated.hasServer && (verb === 'serve' || evaluated.buildable) ? [{ verb, platforms, target }] : [];
                          }).flat(),
                      ];
                      return {
                          externalNodes: config.externalNodes,
                          projects: {
                              [root]: {
                                  ...(evaluated.buildable && { projectType: evaluated.library ? ('library' as const) : ('application' as const) }),
                                  targets,
                                  ...(caches.length > 0 && { clean: { cachePatterns: caches.map(escapeGlob), metadata: { description: 'Under configuration cache, removes the resolved Vite caches' } } }),
                              },
                          },
                          folders: workspace.map(Struct.get('root')),
                          sources: [...config.sources, ...Option.toArray(relativeWithin(evaluated.indexHtml)).map(escapeGlob), ...linkedPackages.flatMap(Struct.get('sources'))],
                          listings: linkedPackages.flatMap(Struct.get('listings')),
                          installed: [
                              ...config.installed,
                              ...evaluated.environments.flatMap(Struct.get('files')),
                              ...[build, serve].flatMap((target) => getEnvPathsForTask(root, target).map((envFile) => join(workspaceRoot, envFile))),
                              ...Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href)),
                          ],
                          environment: ['NODE_ENV', 'NX_LOAD_DOT_ENV_FILES', 'CACHE_DIR', ...evaluated.environments.flatMap(Struct.get('prefixes')).map((prefix) => `${prefix}*`)],
                      };
                  })
                : {};
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
