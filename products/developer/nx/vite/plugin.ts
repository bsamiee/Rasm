import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getEnvPathsForTask, getGraphTimeDotEnvForTask, getServerAddress } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cache, Effect, Glob, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { matchGlobPaths } from 'nx/src/native';

// --- [TYPES] ---------------------------------------------------------------------------

const Exports = Schema.Struct({ exports: Schema.Unknown });
const Input = Schema.declare((input): input is NonNullable<TargetConfiguration['inputs']>[number] => Predicate.isString(input) || Predicate.isObject(input));
const Environment = Schema.Struct(Struct.Record(['files', 'prefixes', 'keys'], Schema.Array(Schema.String)));
const Reply = Schema.Struct({
    page: Schema.String,
    cache: Schema.String,
    library: Schema.Boolean,
    buildable: Schema.Boolean,
    signals: Schema.Boolean,
    served: Schema.Boolean,
    servers: Schema.Record(Schema.Literals(['serve', 'preview']), Schema.Struct({ port: Schema.Int, host: Schema.optionalKey(Schema.String) })),
    inputs: Schema.Array(Input),
    written: Schema.Array(Schema.String),
    building: Environment,
    serving: Schema.Array(Environment),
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
        const { options, workspaceRoot, commands, targetName, isProject, namedInput, readJson, readProjectSettings, relativize, resolveOutput, glob, generatorAt, codegen } = context;
        const contained = (at: string) => Option.liftPredicate(relativize(at), NxWorkspace.isContained);
        const packages = yield* Cache.make({
            capacity: Infinity,
            lookup: Effect.fnUntraced(function* (root: string) {
                const entries = Option.match(readJson(posix.join(root, 'package.json'), Exports), { onNone: Array.empty<string>, onSome: ({ exports }) => entriesOf(exports) }).map((entry) => {
                    const pattern = posix.join(escapeGlob(root), entry.split('*').map(escapeGlob).join('*'));
                    return { at: posix.join(root, entry), pattern };
                });
                const listings = Array.match(entries, { onEmpty: () => [], onNonEmpty: (held) => [`{${held.map(Struct.get('pattern')).join(',')}}`] });
                const tracked = (yield* glob(listings)).flat();
                const missing = entries.filter(({ pattern }) => !matchGlobPaths([pattern], tracked).includes(true));
                const generators = yield* Effect.forEach(missing.length > 0 ? Option.toArray(generatorAt(root)) : [], (generator) => codegen({ root, ...generator }));
                const generated = new Set(generators.flatMap(({ row }) => row.target.outputs ?? []).map((output) => resolveOutput(output, root)));
                return { root, needsBuild: entries.length === 0 || missing.some(({ at }) => !NxWorkspace.ancestorsOrSelf(at).some((folder) => generated.has(folder))), listings, sources: generators.flatMap(Struct.get('sources')) };
            }),
        });
        return (file: string) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            return isProject(root)
                ? Effect.gen(function* () {
                      const outDir = UndefinedOr.map(options.outputPath, (template) => posix.relative(root, resolveOutput(template, root)) || '.');
                      const { platforms, implicitDependencies, ...sections } = readProjectSettings(root);
                      const build = targetName('build');
                      const { evaluated, ...config } = yield* Plugin.config({ context, file, module: import.meta.resolve('#/worker'), reply: Reply, specifiers: ['vite'], task: { environment: getGraphTimeDotEnvForTask(root, build), ...(outDir !== undefined && { outDir }) }, codegen: targetName('codegen') });
                      const { workspace } = Plugin.imports({ workspaceRoot, file, files: evaluated.loaded, specifiers: NxWorkspace.dependencyNames(sections) });
                      const linked = yield* Effect.forEach(
                          workspace.filter((held) => held.root !== root && isProject(held.root)),
                          (held) => Cache.get(packages, held.root),
                          { concurrency: 'unbounded' },
                      );
                      const prerequisites = [...implicitDependencies, ...linked.filter(Struct.get('needsBuild')).map((held) => NxWorkspace.projectSelector(held.root))];
                      const prerequisiteDeps = prerequisites.length > 0 ? [{ projects: prerequisites, target: build }] : [];
                      const outDirArgs = outDir === undefined ? [] : ['--outDir', outDir];
                      const { files, keys } = evaluated.building;
                      const folders = Array.dedupe(evaluated.written.map(relativize));
                      const targets = [
                          ...(evaluated.buildable
                              ? [
                                    {
                                        verb: 'build',
                                        platforms,
                                        target: {
                                            executor: context.nxExecutor('run'),
                                            options: { cwd: root, commands: [['vite', 'build', '--configLoader', 'native', ...outDirArgs, ...(outDir === undefined ? [] : ['--emptyOutDir'])]] },
                                            dependsOn: [...config.dependsOn, ...prerequisiteDeps],
                                            cache: true,
                                            inputs: [
                                                namedInput(root),
                                                ...config.inputs,
                                                ...files
                                                    .filter(existsSync)
                                                    .flatMap((at) => Option.toArray(contained(at)))
                                                    .map((at) => ({ fileset: NxWorkspace.fileset(at), includeIgnored: true })),
                                                ...keys.toSorted().map((env) => ({ env })),
                                                { env: 'NODE_ENV' },
                                                ...evaluated.inputs,
                                            ],
                                            outputs: folders.filter((at) => Array.isReadonlyArrayEmpty(Array.intersection(folders, NxWorkspace.ancestors(at)))).map((at) => NxWorkspace.fileset(at)),
                                            metadata: { description: 'Bundles every environment of the project with Vite', help: Plugin.help(`${commands().exec} vite build --help`, '--mode', 'production') },
                                        } satisfies TargetConfiguration,
                                    },
                                ]
                              : []),
                          ...Record.collect({ serve: { words: ['vite'], flags: [], after: prerequisiteDeps }, preview: { words: ['vite', 'preview'], flags: outDirArgs, after: [build] } }, (verb, { words, flags, after }) => {
                              const address = getServerAddress(evaluated.servers[verb].port, evaluated.servers[verb].host);
                              const target = {
                                  executor: 'nx:run-commands',
                                  options: { cwd: root, command: [...words, '--configLoader', 'native', ...flags] },
                                  dependsOn: [...config.dependsOn, ...after],
                                  continuous: true,
                                  readyWhen: evaluated.signals ? { signal: true } : { port: `{options.port ?? ${address?.port ?? 0}}`, ...UndefinedOr.map(address?.host, (host) => ({ host: `{options.host ?? ${host}}` })) },
                                  metadata: { help: Plugin.help(`${commands().exec} ${words.join(' ')} --help`, '--port', '<port>') },
                              } satisfies TargetConfiguration;
                              return evaluated.served && (verb === 'serve' || evaluated.buildable) ? [{ verb, platforms, target }] : [];
                          }).flat(),
                      ];
                      const environments = [evaluated.building, ...evaluated.serving];
                      return {
                          projects: {
                              [root]: {
                                  ...(evaluated.buildable && { projectType: evaluated.library ? ('library' as const) : ('application' as const) }),
                                  targets,
                                  ...Option.match(contained(evaluated.cache), { onNone: () => ({}), onSome: (cache) => ({ clean: { cachePatterns: [Glob.escape(cache)], metadata: { description: `Under configuration cache, removes Vite cacheDir ${cache}` } } }) }),
                              },
                          },
                          folders: workspace.map(Struct.get('root')),
                          sources: [...config.sources, ...Option.toArray(contained(evaluated.page)).map(escapeGlob), ...linked.flatMap(Struct.get('sources'))],
                          listings: linked.flatMap(Struct.get('listings')),
                          installed: [...config.installed, ...environments.flatMap(Struct.get('files')), ...getEnvPathsForTask(root, build).map((at) => join(workspaceRoot, at)), ...Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href))],
                          environment: ['NODE_ENV', ...environments.flatMap(Struct.get('prefixes')).map((prefix) => `${prefix}*`)],
                      };
                  })
                : {};
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
