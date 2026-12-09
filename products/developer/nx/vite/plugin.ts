import { findPackageJSON } from 'node:module';
import { join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { paths } from '@rasm/nx/workspace/paths';
import { Array, Effect, Glob, Option, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['outputPath'], Schema.optionalKey(Schema.NonEmptyString)))) {}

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

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/vite.config.{js,mjs,ts,cjs,mts,cts}',
    technology: 'vite',
    options: Options,
    nodes: Effect.fnUntraced(function* (_missed, { options, workspaceRoot, exec, targetName, targetGlob, isProject, input, relativize, resolveOutput, unregistered }) {
        const [{ getServerAddress, quoteShellArg }, { evaluate }, { readTsconfigEmit }] = yield* Effect.all([Effect.promise(() => import('@nx/devkit/internal')), Effect.promise(() => import('@rasm/nx/worker/evaluate')), Effect.promise(() => import('@rasm/nx/workspace/tsconfig'))], { concurrency: 'unbounded' });
        const envPrefixRuntime = `node -p ${quoteShellArg('Object.entries(process.env).filter(([name]) => process.argv.slice(1).some((prefix) => name.startsWith(prefix))).sort().join()')} --`;
        const tsconfigCache: NonNullable<Parameters<typeof readTsconfigEmit>[2]> = new Map();
        return (file: string) => {
            const root = posix.dirname(file);
            return isProject(root)
                ? Effect.gen(function* () {
                      const outDir = UndefinedOr.map(options.outputPath, (template) => posix.relative(root, resolveOutput(template, root)) || '.');
                      const resolved = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: Reply, source: { workspaceRoot, file }, task: { ...(outDir !== undefined && { outDir }) } });
                      const tsEmit = readTsconfigEmit(workspaceRoot, root, tsconfigCache);
                      const { packages, installed } = evaluate.findPackages({ workspaceRoot, file, specifiers: ['vite'], loaded: resolved.loaded });
                      const sourceInput = input(root);
                      const configInput = yield* evaluate.configInputs({ workspaceRoot, root, input: sourceInput, loaded: resolved.loaded, packages, codegen: targetGlob('codegen'), jsonCache: tsconfigCache });
                      const contained = (at: string) => Option.liftPredicate(relativize(at), paths.isContained);
                      const folders = Array.dedupe(resolved.written.map(relativize));
                      const cache = Option.getOrUndefined(contained(resolved.cache));
                      const hybrid = resolved.buildable && tsEmit.emitting;
                      const buildTarget = hybrid ? targetName('build', 'vite') : targetName('build');
                      const outDirArgs = outDir === undefined ? [] : ['--outDir', outDir];
                      const sharedInputs: NonNullable<TargetConfiguration['inputs']> = [
                          sourceInput,
                          ...configInput.inputs,
                          ...Option.fromUndefinedOr(resolved.env.directory)
                              .pipe(Option.flatMap(contained), Option.toArray)
                              .map((at) => ({ fileset: paths.fileset(at, '.env*'), includeIgnored: true })),
                          ...(resolved.env.prefixes.length > 0 ? [{ runtime: `${envPrefixRuntime} ${resolved.env.prefixes.map(quoteShellArg).join(' ')}` }] : []),
                          { env: 'NODE_ENV' },
                      ];
                      const targets = resolved.buildable
                          ? [
                                {
                                    verb: 'build',
                                    ...(hybrid && { tool: 'vite' }),
                                    target: {
                                        executor: 'nx:run-commands',
                                        options: { cwd: root, command: ['vite', 'build', '--configLoader', 'native', ...outDirArgs, ...(outDir === undefined ? [] : ['--emptyOutDir'])] },
                                        dependsOn: [...configInput.dependsOn, `^${targetGlob('build')}`],
                                        cache: true,
                                        inputs: [...sharedInputs, ...(resolved.singleExecutable ? [{ runtime: 'node --version' }] : [])],
                                        outputs: folders.filter((to) => !folders.some((other) => other !== to && paths.ancestors(to).includes(other))).map((at) => paths.fileset(at)),
                                        metadata: { help: { command: `${exec()} vite build --help`, example: { args: ['--mode', 'production'] } } },
                                    } satisfies TargetConfiguration,
                                },
                                ...(resolved.served
                                    ? Record.collect(
                                          {
                                              serve: { words: ['vite'], flags: [], after: [] },
                                              preview: { words: ['vite', 'preview'], flags: outDirArgs, after: [buildTarget] },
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
                                  targets,
                                  ...(cache !== undefined && { clean: { cachePatterns: [Glob.escape(cache)], metadata: { description: `Under configuration cache, removes Vite cacheDir ${cache}` } } }),
                              },
                          },
                          sources: Array.dedupe([...resolved.loaded.map(escapeGlob), ...configInput.tsconfigs.map(escapeGlob), ...tsEmit.sources, ...Option.toArray(contained(resolved.page)).map(escapeGlob), ...Option.toArray(ownerRelative).map(escapeGlob)]),
                          installed: Array.dedupe([...installed, ...tsEmit.installed, ...resolved.env.files, ...(owner !== undefined && Option.isNone(ownerRelative) ? [owner] : [])]),
                          environment: ['NODE_ENV', ...resolved.env.prefixes.map((prefix) => `${prefix}*`)],
                      };
                  })
                : unregistered(root);
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
