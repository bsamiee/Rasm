import { findPackageJSON } from 'node:module';
import { join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getServerAddress, quoteShellArg } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Effect, Glob, Option, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENV_PREFIX_RUNTIME = `node -p ${quoteShellArg('Object.entries(process.env).filter(([name]) => process.argv.slice(1).some((prefix) => name.startsWith(prefix))).sort().join()')} --`;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['outputPath', 'buildTargetName', 'serveTargetName', 'previewTargetName', 'cleanTargetName'], Schema.optionalKey(Schema.NonEmptyString)))) {}

const Reply = Schema.Struct({
    page: Schema.String,
    cache: Schema.String,
    library: Schema.Boolean,
    buildable: Schema.Boolean,
    signals: Schema.Boolean,
    served: Schema.Boolean,
    servers: Schema.Record(Schema.Literals(['serve', 'preview']), Schema.Struct({ port: Schema.Int, host: Schema.optionalKey(Schema.String) })),
    singleExecutable: Schema.Boolean,
    written: Schema.Array(Schema.String),
    env: Schema.Struct({
        directory: Schema.optionalKey(Schema.String),
        files: Schema.Array(Schema.String),
        prefixes: Schema.Array(Schema.String),
    }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '**/vite.config.{js,mjs,ts,cjs,mts,cts}',
    technology: 'vite',
    options: Options,
    nodes:
        (_missed, { options, workspaceRoot, exec, targetName, isProject, input, relativize, resolveOutput, unregistered }) =>
        (file) => {
            const root = posix.dirname(file);
            return isProject(root)
                ? Effect.gen(function* () {
                      const outDir = UndefinedOr.map(options.outputPath, (template) => posix.relative(root, resolveOutput(template, root)) || '.');
                      const resolve = (command: 'build' | 'serve') => evaluate({ worker: import.meta.resolve('#/worker'), reply: Reply, source: { workspaceRoot, file }, task: { command, ...(outDir !== undefined && { outDir }) } });
                      const build = yield* resolve('build');
                      const serve = build.buildable && !build.served ? yield* Effect.option(resolve('serve')) : Option.none();
                      const loads = [build, ...Option.toArray(serve)];
                      const resolved = {
                          ...build,
                          signals: loads.some(Struct.get('signals')),
                          served: loads.some(Struct.get('served')),
                          servers: Option.getOrElse(serve, () => build).servers,
                          singleExecutable: loads.some(Struct.get('singleExecutable')),
                          env: { ...build.env, files: Array.dedupe(loads.flatMap(({ env }) => env.files)), prefixes: Array.dedupe(loads.flatMap(({ env }) => env.prefixes)) },
                          loaded: Array.dedupe(loads.flatMap(Struct.get('loaded'))),
                      };
                      const { packages, installed } = evaluate.findPackages({ workspaceRoot, file, specifiers: ['vite'], loaded: resolved.loaded });
                      const sourceInput = input(root);
                      const configInput = yield* evaluate.configInputs({ workspaceRoot, root, input: sourceInput, loaded: resolved.loaded, packages });
                      const contained = (at: string) => Option.liftPredicate(relativize(at), paths.isContained);
                      const folders = Array.dedupe(resolved.written.map(relativize));
                      const cache = Option.getOrUndefined(contained(resolved.cache));
                      const buildName = targetName('build');
                      const outDirArgs = outDir === undefined ? [] : ['--outDir', outDir];
                      const sharedInputs: NonNullable<TargetConfiguration['inputs']> = [
                          sourceInput,
                          ...configInput.inputs,
                          ...Option.fromUndefinedOr(resolved.env.directory).pipe(
                              Option.flatMap(contained),
                              Option.map((at) => ({ fileset: posix.join('{workspaceRoot}', escapeGlob(at), '.env*'), includeIgnored: true })),
                              Option.toArray,
                          ),
                          ...(resolved.env.prefixes.length > 0 ? [{ runtime: `${ENV_PREFIX_RUNTIME} ${resolved.env.prefixes.map(quoteShellArg).join(' ')}` }] : []),
                          { env: 'NODE_ENV' },
                      ];
                      const targets = resolved.buildable
                          ? [
                                {
                                    verb: 'build',
                                    target: {
                                        executor: 'nx:run-commands',
                                        options: { cwd: root, command: ['vite', 'build', '--configLoader', 'native', ...outDirArgs, ...(outDir === undefined ? [] : ['--emptyOutDir'])] },
                                        dependsOn: [...configInput.dependsOn, `^${buildName}`],
                                        cache: true,
                                        inputs: [...sharedInputs, ...(resolved.singleExecutable ? [{ runtime: 'node --version' }] : [])],
                                        outputs: folders.filter((to) => !folders.some((other) => other !== to && paths.ancestors(to).includes(other))).map((at) => posix.join('{workspaceRoot}', escapeGlob(at))),
                                        metadata: { help: { command: `${exec()} vite build --help`, example: { args: ['--mode', 'production'] } } },
                                    } satisfies TargetConfiguration,
                                },
                                ...(resolved.served
                                    ? Record.collect(
                                          {
                                              serve: { words: ['vite'], flags: [], after: [] },
                                              preview: { words: ['vite', 'preview'], flags: outDirArgs, after: [buildName] },
                                          },
                                          (verb, { words, flags, after }) => {
                                              const address = getServerAddress(resolved.servers[verb].port, resolved.servers[verb].host);
                                              return {
                                                  verb,
                                                  target: {
                                                      executor: 'nx:run-commands',
                                                      options: { cwd: root, command: [...words, '--configLoader', 'native', ...flags] },
                                                      dependsOn: [...configInput.dependsOn, ...after],
                                                      inputs: sharedInputs,
                                                      continuous: true,
                                                      readyWhen: resolved.signals ? { signal: true } : { port: `{options.port ?? ${address?.port ?? 0}}`, ...UndefinedOr.map(address?.host, (host) => ({ host: `{options.host ?? ${host}}` })) },
                                                      metadata: { help: { command: `${exec()} ${words.join(' ')} --help`, example: { args: ['--port', '<port>'] } } },
                                                  } satisfies TargetConfiguration,
                                              };
                                          },
                                      )
                                    : []),
                            ]
                          : [];
                      const owner = findPackageJSON(pathToFileURL(join(workspaceRoot, file)));
                      const ownerRelative = Option.flatMap(Option.fromUndefinedOr(owner), contained);
                      return {
                          projects: {
                              [root]: {
                                  ...(resolved.buildable && { projectType: resolved.library ? ('library' as const) : ('application' as const) }),
                                  ...(targets.length > 0 && { targets }),
                                  ...(cache !== undefined && { clean: { cachePatterns: [Glob.escape(cache)], metadata: { description: `Under configuration cache, removes Vite cacheDir ${cache}` } } }),
                              },
                          },
                          sources: Array.dedupe([...resolved.loaded, ...configInput.tsconfigs, ...Option.toArray(contained(resolved.page)), posix.join(root, 'package.json'), posix.join(root, 'project.json'), ...Option.toArray(ownerRelative)]).map(escapeGlob),
                          installed: Array.dedupe([...installed, ...resolved.env.files, ...(owner !== undefined && Option.isNone(ownerRelative) ? [owner] : [])]),
                          environment: ['NODE_ENV', ...resolved.env.prefixes.map((prefix) => `${prefix}*`)],
                      };
                  })
                : unregistered(root);
        },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
