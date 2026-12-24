import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getEnvPathsForTask, getGraphTimeDotEnvForTask, getServerAddress } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Cache, Effect, Glob, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct(Struct.Record(['outputPath'], Schema.optionalKey(Schema.NonEmptyString)));
const ProjectSettings = Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ platforms: Schema.Array(NxWorkspace.Platform).pipe(Schema.optionalKey) })), implicitDependencies: Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const Manifest = Schema.Struct({ ...WorkspaceDependencies.fields, os: Schema.String.pipe(Schema.Array, Schema.optionalKey), nx: Schema.optionalKey(ProjectSettings) });
const Exports = Schema.Struct({ exports: Schema.Unknown });
const decodeDeclaredBuild = Schema.decodeUnknownOption(Schema.Struct({ inputs: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey) }));
const Input = Schema.Union([Schema.Struct({ runtime: Schema.String }), Schema.Struct({ env: Schema.String }), Schema.Struct({ fileset: Schema.String, includeIgnored: Schema.optionalKey(Schema.Boolean) }), Schema.Struct({ externalDependencies: Schema.Array(Schema.String).pipe(Schema.mutable) })]);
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
const hasHostInput = (entries: readonly unknown[]): boolean => entries.some((entry) => Predicate.isObject(entry) && ('runtime' in entry || 'env' in entry));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/vite.config.{js,mjs,ts,cjs,mts,cts}',
    technology: 'vite',
    options: Options,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot, exec, targetName, isProject, input, readJson, readDeclaredTargets, relativize, resolveOutput, unregistered, glob, generatorAt, codegen } = context;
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
                const missing = entries.filter(({ pattern }) => !tracked.some((at) => posix.matchesGlob(at, pattern)));
                const generators = yield* Effect.forEach(missing.length > 0 ? Option.toArray(generatorAt(root)) : [], (generator) => codegen({ root, ...generator }));
                const generated = new Set(generators.flatMap(({ row }) => row.target.outputs ?? []).map((output) => resolveOutput(output, root)));
                return { root, built: entries.length === 0 || missing.some(({ at }) => !NxWorkspace.ancestorsOrSelf(at).some((folder) => generated.has(folder))), listings, sources: generators.flatMap(Struct.get('sources')) };
            }),
        });
        return (file: string) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            return isProject(root)
                ? Effect.gen(function* () {
                      const outDir = UndefinedOr.map(options.outputPath, (template) => posix.relative(root, resolveOutput(template, root)) || '.');
                      const manifest = readJson(posix.join(root, 'package.json'), Manifest);
                      const projectSettings = readJson(posix.join(root, 'project.json'), ProjectSettings);
                      const manifestPlatforms = NxWorkspace.platforms(Option.getOrUndefined(manifest)?.os ?? []);
                      const declaredPlatforms = Option.orElse(projectSettings, () => Option.flatMapNullishOr(manifest, Struct.get('nx'))).pipe(
                          Option.flatMapNullishOr(({ metadata }) => metadata?.platforms),
                          Option.getOrUndefined,
                      );
                      const platforms = declaredPlatforms === undefined ? manifestPlatforms : manifestPlatforms.filter((system) => declaredPlatforms.includes(system));
                      const bundled = manifest.pipe(Option.match({ onNone: Array.empty<string>, onSome: (held) => WorkspaceDependencies.names(held, ['dependencies', 'optionalDependencies']) }));
                      const build = targetName('build');
                      const { evaluated, ...loaded } = yield* Plugin.config({ context, file, worker: import.meta.resolve('#/worker'), reply: Reply, specifiers: ['vite', ...bundled], task: { environment: getGraphTimeDotEnvForTask(root, build), ...(outDir !== undefined && { outDir }) }, codegen: targetName('codegen') });
                      const { workspace } = Plugin.imports({ workspaceRoot, file, files: evaluated.loaded, specifiers: Option.match(manifest, { onNone: Array.empty<string>, onSome: (held) => WorkspaceDependencies.names(held) }) });
                      const linked = yield* Effect.forEach(
                          workspace.filter((held) => held.root !== root && isProject(held.root)),
                          (held) => Cache.get(packages, held.root),
                          { concurrency: 'unbounded' },
                      );
                      const stated = [projectSettings, Option.flatMapNullishOr(manifest, Struct.get('nx'))].flatMap(Option.toArray).flatMap(({ implicitDependencies = [] }) => implicitDependencies.filter((name) => !name.startsWith('!')));
                      const prerequisites = Array.dedupe([...stated, ...linked.filter(Struct.get('built')).map((held) => NxWorkspace.projectAt(held.root))]);
                      const prerequisiteDeps = prerequisites.length > 0 ? [{ projects: prerequisites, target: build }] : [];
                      const outDirArgs = outDir === undefined ? [] : ['--outDir', outDir];
                      const { files, keys } = evaluated.building;
                      const presentFiles = files.filter(existsSync);
                      const folders = Array.dedupe(evaluated.written.map(relativize));
                      const declaredBuildInputs = decodeDeclaredBuild(readDeclaredTargets(root)[build]).pipe(Option.flatMapNullishOr(Struct.get('inputs')), Option.getOrElse(Array.empty<unknown>));
                      const portable = platforms.includes('linux') && keys.length === 0 && presentFiles.length === 0 && !hasHostInput(evaluated.inputs) && !hasHostInput(declaredBuildInputs);
                      const targets = evaluated.buildable
                          ? [
                                {
                                    verb: 'build',
                                    portable,
                                    platforms,
                                    target: {
                                        executor: context.nxExecutor('run'),
                                        options: { cwd: root, commands: [['vite', 'build', '--configLoader', 'native', ...outDirArgs, ...(outDir === undefined ? [] : ['--emptyOutDir'])]] },
                                        dependsOn: [...loaded.dependsOn, ...prerequisiteDeps],
                                        cache: true,
                                        inputs: [input(root), ...loaded.inputs, ...presentFiles.flatMap((at) => Option.toArray(contained(at))).map((at) => ({ fileset: NxWorkspace.fileset(at), includeIgnored: true })), ...keys.toSorted().map((env) => ({ env })), { env: 'NODE_ENV' }, ...evaluated.inputs],
                                        outputs: folders.filter((to) => !folders.some((other) => other !== to && NxWorkspace.ancestors(to).includes(other))).map((at) => NxWorkspace.fileset(at)),
                                        metadata: { description: 'Bundles every environment of the project with Vite', help: Plugin.help(`${exec()} vite build --help`, '--mode', 'production') },
                                    } satisfies TargetConfiguration,
                                },
                                ...(evaluated.served
                                    ? Record.collect({ serve: { words: ['vite'], flags: [], after: prerequisiteDeps }, preview: { words: ['vite', 'preview'], flags: outDirArgs, after: [build] } }, (verb, { words, flags, after }) => {
                                          const address = getServerAddress(evaluated.servers[verb].port, evaluated.servers[verb].host);
                                          return {
                                              verb,
                                              platforms,
                                              target: {
                                                  executor: 'nx:run-commands',
                                                  options: { cwd: root, command: [...words, '--configLoader', 'native', ...flags] },
                                                  dependsOn: [...loaded.dependsOn, ...after],
                                                  continuous: true,
                                                  readyWhen: evaluated.signals ? { signal: true } : { port: `{options.port ?? ${address?.port ?? 0}}`, ...UndefinedOr.map(address?.host, (host) => ({ host: `{options.host ?? ${host}}` })) },
                                                  metadata: { help: Plugin.help(`${exec()} ${words.join(' ')} --help`, '--port', '<port>') },
                                              } satisfies TargetConfiguration,
                                          };
                                      })
                                    : []),
                            ]
                          : [];
                      const environments = [evaluated.building, ...evaluated.serving];
                      const [insideOwner, outsideOwner] = Array.partition(Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href)), (at) => Result.fromOption(contained(at), () => at));
                      return {
                          projects: {
                              [root]: {
                                  ...(evaluated.buildable && { projectType: evaluated.library ? ('library' as const) : ('application' as const) }),
                                  targets,
                                  ...Option.match(contained(evaluated.cache), { onNone: () => ({}), onSome: (cache) => ({ clean: { cachePatterns: [Glob.escape(cache)], metadata: { description: `Under configuration cache, removes Vite cacheDir ${cache}` } } }) }),
                              },
                          },
                          sources: Array.dedupe([...loaded.sources, ...Option.toArray(contained(evaluated.page)).map(escapeGlob), ...insideOwner.map(escapeGlob), ...workspace.map((held) => escapeGlob(posix.join(held.root, 'package.json'))), ...linked.flatMap(Struct.get('sources'))]),
                          listings: Array.dedupe(linked.flatMap(Struct.get('listings'))),
                          installed: Array.dedupe([...loaded.installed, ...environments.flatMap(Struct.get('files')), ...getEnvPathsForTask(root, build).map((at) => join(workspaceRoot, at)), ...outsideOwner]),
                          environment: ['NODE_ENV', ...environments.flatMap(Struct.get('prefixes')).map((prefix) => `${prefix}*`)],
                      };
                  })
                : unregistered(root);
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
