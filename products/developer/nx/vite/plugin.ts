import { join, posix } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getGraphTimeDotEnvForTask, getServerAddress } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Glob, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct(Struct.Record(['outputPath'], Schema.optionalKey(Schema.NonEmptyString)));
const Input = Schema.Union([Schema.Struct({ runtime: Schema.String }), Schema.Struct({ env: Schema.String }), Schema.Struct({ fileset: Schema.String, includeIgnored: Schema.optionalKey(Schema.Boolean) }), Schema.Struct({ externalDependencies: Schema.Array(Schema.String).pipe(Schema.mutable) })]);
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
    env: Schema.Struct({ directory: Schema.optionalKey(Schema.String), files: Schema.Array(Schema.String), prefixes: Schema.Array(Schema.String), keys: Schema.Array(Schema.String) }),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/vite.config.{js,mjs,ts,cjs,mts,cts}',
    technology: 'vite',
    options: Options,
    nodes: (_missed, context) => {
        const { options, workspaceRoot, exec, targetName, isProject, input, relativize, resolveOutput, glob, unregistered } = context;
        const tsconfigCache: NonNullable<Parameters<typeof Plugin.readTsconfigEmit>[2]> = new Map();
        const contained = (at: string) => Option.liftPredicate(relativize(at), NxWorkspace.isContained);
        return (file: string) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            return isProject(root)
                ? Effect.gen(function* () {
                      const outDir = UndefinedOr.map(options.outputPath, (template) => posix.relative(root, resolveOutput(template, root)) || '.');
                      const { evaluated, ...loaded } = yield* Plugin.config({ context, file, worker: import.meta.resolve('#/worker'), reply: Reply, specifiers: ['vite'], task: { ...(outDir !== undefined && { outDir }) }, codegen: targetName('codegen') });
                      const tsEmit = Plugin.readTsconfigEmit(workspaceRoot, root, tsconfigCache);
                      const build = targetName('build');
                      const listings = [posix.join(escapeGlob(root), '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}')];
                      const modules = (yield* glob(listings)).flat();
                      const folders = Array.dedupe(evaluated.written.map(relativize));
                      const outDirArgs = outDir === undefined ? [] : ['--outDir', outDir];
                      const envInputs = Array.dedupe([...evaluated.env.keys, ...Object.keys(getGraphTimeDotEnvForTask(root, build, undefined, undefined, process.env)).filter((key) => evaluated.env.prefixes.some((prefix) => key.startsWith(prefix)))])
                          .toSorted()
                          .map((name) => ({ env: name }));
                      const buildInputs: NonNullable<TargetConfiguration['inputs']> = [
                          input(root),
                          ...loaded.inputs,
                          ...Option.fromUndefinedOr(evaluated.env.directory)
                              .pipe(Option.flatMap(contained), Option.toArray)
                              .map((at) => ({ fileset: NxWorkspace.fileset(at, '.env*'), includeIgnored: true })),
                          ...envInputs,
                          { env: 'NODE_ENV' },
                          ...evaluated.inputs,
                      ];
                      const targets = evaluated.buildable
                          ? [
                                {
                                    verb: 'build',
                                    merge: tsEmit.emitting,
                                    modules,
                                    target: {
                                        executor: context.nxExecutor('run'),
                                        weight: context.cores,
                                        options: { cwd: root, commands: [['vite', 'build', '--configLoader', 'native', ...outDirArgs, ...(outDir === undefined ? [] : ['--emptyOutDir'])]] },
                                        dependsOn: [...loaded.dependsOn, `^${build}`],
                                        cache: true,
                                        inputs: buildInputs,
                                        outputs: folders.filter((to) => !folders.some((other) => other !== to && NxWorkspace.ancestors(to).includes(other))).map((at) => NxWorkspace.fileset(at)),
                                        metadata: { help: Plugin.help(`${exec()} vite build --help`, '--mode', 'production') },
                                    } satisfies TargetConfiguration,
                                },
                                ...(evaluated.served
                                    ? Record.collect({ serve: { words: ['vite'], flags: [], after: [] }, preview: { words: ['vite', 'preview'], flags: outDirArgs, after: [build] } }, (verb, { words, flags, after }) => {
                                          const address = getServerAddress(evaluated.servers[verb].port, evaluated.servers[verb].host);
                                          return {
                                              verb,
                                              modules,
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
                      const [insideOwner, outsideOwner] = Array.partition(Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href)), (at) => Result.fromOption(contained(at), () => at));
                      return {
                          projects: {
                              [root]: {
                                  ...(evaluated.buildable && { projectType: evaluated.library ? ('library' as const) : ('application' as const) }),
                                  targets,
                                  ...Option.match(contained(evaluated.cache), { onNone: () => ({}), onSome: (cache) => ({ clean: { cachePatterns: [Glob.escape(cache)], metadata: { description: `Under configuration cache, removes Vite cacheDir ${cache}` } } }) }),
                              },
                          },
                          sources: Array.dedupe([...loaded.sources, ...Option.toArray(contained(evaluated.page)).map(escapeGlob), ...insideOwner.map(escapeGlob), ...tsEmit.sources]),
                          listings,
                          installed: Array.dedupe([...loaded.installed, ...evaluated.env.files, ...outsideOwner, ...tsEmit.installed]),
                          environment: ['NODE_ENV', ...evaluated.env.prefixes.map((prefix) => `${prefix}*`)],
                      };
                  })
                : unregistered(root);
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
