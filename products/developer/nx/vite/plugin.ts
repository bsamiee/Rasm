import { join, posix } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getGraphTimeDotEnvForTask, getServerAddress } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Effect, Glob, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct(Struct.Record(['outputPath'], Schema.optionalKey(Schema.NonEmptyString)));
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
    builds: Schema.Array(Schema.Struct({ mode: Schema.optionalKey(Schema.String), inputs: Schema.Array(Input), written: Schema.Array(Schema.String), ...Environment.fields })),
    serving: Schema.Array(Environment),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/vite.config.{js,mjs,ts,cjs,mts,cts}',
    technology: 'vite',
    options: Options,
    nodes: (_missed, context) => {
        const { options, workspaceRoot, exec, targetName, isProject, input, readJson, relativize, resolveOutput, glob, generated, unregistered } = context;
        const contained = (at: string) => Option.liftPredicate(relativize(at), NxWorkspace.isContained);
        return (file: string) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            return isProject(root)
                ? Effect.gen(function* () {
                      const outDir = UndefinedOr.map(options.outputPath, (template) => posix.relative(root, resolveOutput(template, root)) || '.');
                      const bundled = readJson(posix.join(root, 'package.json'), WorkspaceDependencies).pipe(Option.match({ onNone: Array.empty<string>, onSome: (manifest) => WorkspaceDependencies.names(manifest, ['dependencies', 'optionalDependencies']) }));
                      const { evaluated, ...loaded } = yield* Plugin.config({ context, file, worker: import.meta.resolve('#/worker'), reply: Reply, specifiers: ['vite', ...bundled], task: { ...(outDir !== undefined && { outDir }) }, codegen: targetName('codegen') });
                      const build = targetName('build');
                      const listings = [posix.join(escapeGlob(root), '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}')];
                      const reads = generated((yield* glob(listings)).flat());
                      const outDirArgs = outDir === undefined ? [] : ['--outDir', outDir];
                      const builds = evaluated.builds.map(({ mode, inputs, written, files, prefixes, keys }) => {
                          const name = mode === undefined ? build : `${build}--${mode}`;
                          const folders = Array.dedupe(written.map(relativize));
                          const variables = Array.dedupe([...keys, ...Object.keys(getGraphTimeDotEnvForTask(root, name, undefined, undefined, process.env)).filter((key) => prefixes.some((prefix) => key.startsWith(prefix)))]).toSorted();
                          return {
                              name,
                              target: {
                                  executor: context.nxExecutor('run'),
                                  weight: context.cores,
                                  options: { cwd: root, commands: [['vite', 'build', '--configLoader', 'native', ...Array.fromNullishOr(mode).flatMap((stated) => ['--mode', stated]), ...outDirArgs, ...(outDir === undefined ? [] : ['--emptyOutDir'])]] },
                                  dependsOn: [...loaded.dependsOn, ...reads.dependsOn, `^${build}`],
                                  cache: true,
                                  inputs: [input(root), ...loaded.inputs, ...files.flatMap((at) => Option.toArray(contained(at))).map((at) => ({ fileset: NxWorkspace.fileset(at), includeIgnored: true })), ...variables.map((env) => ({ env })), { env: 'NODE_ENV' }, ...inputs],
                                  outputs: folders.filter((to) => !folders.some((other) => other !== to && NxWorkspace.ancestors(to).includes(other))).map((at) => NxWorkspace.fileset(at)),
                                  metadata: { description: `Bundles the project with Vite${mode === undefined ? '' : ` in mode ${mode}`}`, help: Plugin.help(`${exec()} vite build --help`, '--mode', mode ?? 'production') },
                              } satisfies TargetConfiguration,
                          };
                      });
                      const targets = evaluated.buildable
                          ? [
                                ...builds,
                                ...(evaluated.served
                                    ? Record.collect({ serve: { words: ['vite'], flags: [], after: [] }, preview: { words: ['vite', 'preview'], flags: outDirArgs, after: [build] } }, (verb, { words, flags, after }) => {
                                          const address = getServerAddress(evaluated.servers[verb].port, evaluated.servers[verb].host);
                                          return {
                                              verb,
                                              target: {
                                                  executor: 'nx:run-commands',
                                                  options: { cwd: root, command: [...words, '--configLoader', 'native', ...flags] },
                                                  dependsOn: [...loaded.dependsOn, ...reads.dependsOn, ...after],
                                                  continuous: true,
                                                  readyWhen: evaluated.signals ? { signal: true } : { port: `{options.port ?? ${address?.port ?? 0}}`, ...UndefinedOr.map(address?.host, (host) => ({ host: `{options.host ?? ${host}}` })) },
                                                  metadata: { help: Plugin.help(`${exec()} ${words.join(' ')} --help`, '--port', '<port>') },
                                              } satisfies TargetConfiguration,
                                          };
                                      })
                                    : []),
                            ]
                          : [];
                      const environments = [...evaluated.builds, ...evaluated.serving];
                      const [insideOwner, outsideOwner] = Array.partition(Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href)), (at) => Result.fromOption(contained(at), () => at));
                      return {
                          projects: {
                              [root]: {
                                  ...(evaluated.buildable && { projectType: evaluated.library ? ('library' as const) : ('application' as const) }),
                                  targets,
                                  ...Option.match(contained(evaluated.cache), { onNone: () => ({}), onSome: (cache) => ({ clean: { cachePatterns: [Glob.escape(cache)], metadata: { description: `Under configuration cache, removes Vite cacheDir ${cache}` } } }) }),
                              },
                          },
                          sources: Array.dedupe([...loaded.sources, ...Option.toArray(contained(evaluated.page)).map(escapeGlob), ...insideOwner.map(escapeGlob), ...loaded.workspace.map((held) => escapeGlob(posix.join(held.root, 'package.json'))), ...reads.sources]),
                          listings,
                          installed: Array.dedupe([...loaded.installed, ...environments.flatMap(Struct.get('files')), ...outsideOwner]),
                          environment: ['NODE_ENV', ...environments.flatMap(({ prefixes }) => prefixes.map((prefix) => `${prefix}*`))],
                      };
                  })
                : unregistered(root);
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
