import { findPackageJSON } from 'node:module';
import { join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Glob, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['outputPath'], Schema.optionalKey(Schema.NonEmptyString)))) {}

const Input = Schema.Union([
    Schema.Struct({ runtime: Schema.String }),
    Schema.Struct({ env: Schema.String }),
    Schema.Struct({ fileset: Schema.String, includeIgnored: Schema.optionalKey(Schema.Boolean) }),
    Schema.Struct({ externalDependencies: Schema.Array(Schema.String).pipe(Schema.mutable) }),
]);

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
    nodes: Effect.fnUntraced(function* (_missed, { options, workspaceRoot, exec, execWords, nxExecutor, targetName, isProject, input, relativize, resolveOutput, unregistered, readDeclaredTargets }) {
        const [{ getServerAddress, quoteShellArg }, { evaluate }] = yield* Effect.all([Effect.promise(() => import('@nx/devkit/internal')), Effect.promise(() => import('@rasm/nx/evaluate'))], { concurrency: 'unbounded' });
        const envPrefixRuntime = `node -p ${quoteShellArg('Object.entries(process.env).filter(([name]) => process.argv.slice(1).some((prefix) => name.startsWith(prefix))).sort().join()')} --`;
        const tsconfigCache: NonNullable<Parameters<typeof NxWorkspace.readTsconfigEmit>[2]> = new Map();
        return (file: string) => {
            const root = posix.dirname(file);
            return isProject(root)
                ? Effect.gen(function* () {
                      const outDir = UndefinedOr.map(options.outputPath, (template) => posix.relative(root, resolveOutput(template, root)) || '.');
                      const resolved = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: Reply, source: { workspaceRoot, file }, task: { ...(outDir !== undefined && { outDir }) } });
                      const { packages, installed } = NxWorkspace.findPackages({ workspaceRoot, file, specifiers: ['vite'], loaded: resolved.loaded });
                      const sourceInput = input(root);
                      const configInput = NxWorkspace.configInputs({ workspaceRoot, root, input: sourceInput, loaded: resolved.loaded, packages, codegen: targetName('codegen'), declared: readDeclaredTargets(root), jsonCache: tsconfigCache });
                      const contained = (at: string) => Option.liftPredicate(relativize(at), NxWorkspace.isContained);
                      const folders = Array.dedupe(resolved.written.map(relativize));
                      const outDirArgs = outDir === undefined ? [] : ['--outDir', outDir];
                      const sharedInputs: NonNullable<TargetConfiguration['inputs']> = [
                          sourceInput,
                          ...configInput.inputs,
                          ...Option.fromUndefinedOr(resolved.env.directory)
                              .pipe(Option.flatMap(contained), Option.toArray)
                              .map((at) => ({ fileset: NxWorkspace.fileset(at, '.env*'), includeIgnored: true })),
                          ...(resolved.env.prefixes.length > 0 ? [{ runtime: `${envPrefixRuntime} ${resolved.env.prefixes.map(quoteShellArg).join(' ')}` }] : []),
                          { env: 'NODE_ENV' },
                      ];
                      const targets = resolved.buildable
                          ? [
                                {
                                    verb: 'build',
                                    merge: true,
                                    target: {
                                        executor: nxExecutor('run'),
                                        options: { cwd: root, commands: [[...execWords(), 'vite', 'build', '--configLoader', 'native', ...outDirArgs, ...(outDir === undefined ? [] : ['--emptyOutDir'])]] },
                                        dependsOn: configInput.dependsOn,
                                        cache: true,
                                        inputs: [...sharedInputs, ...resolved.inputs],
                                        outputs: folders.filter((to) => !folders.some((other) => other !== to && NxWorkspace.ancestors(to).includes(other))).map((at) => NxWorkspace.fileset(at)),
                                        metadata: { help: { command: `${exec()} vite build --help`, example: { args: ['--mode', 'production'] } } },
                                    } satisfies TargetConfiguration,
                                },
                                ...(resolved.served
                                    ? Record.collect(
                                          {
                                              serve: { words: ['vite'], flags: [], after: [] },
                                              preview: { words: ['vite', 'preview'], flags: outDirArgs, after: [targetName('build')] },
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
                      const [outsideOwner, insideOwner] = Array.partition(Array.fromNullishOr(findPackageJSON(pathToFileURL(join(workspaceRoot, file)))), (at) => Result.fromOption(contained(at), () => at));
                      return {
                          projects: {
                              [root]: {
                                  ...(resolved.buildable && { projectType: resolved.library ? ('library' as const) : ('application' as const) }),
                                  targets,
                                  ...Option.match(contained(resolved.cache), { onNone: () => ({}), onSome: (cache) => ({ clean: { cachePatterns: [Glob.escape(cache)], metadata: { description: `Under configuration cache, removes Vite cacheDir ${cache}` } } }) }),
                              },
                          },
                          sources: Array.dedupe([...resolved.loaded.map(escapeGlob), ...configInput.tsconfigs.map(escapeGlob), ...Option.toArray(contained(resolved.page)).map(escapeGlob), ...insideOwner.map(escapeGlob)]),
                          installed: Array.dedupe([...installed, ...resolved.env.files, ...outsideOwner]),
                          environment: ['NODE_ENV', ...resolved.env.prefixes.map((prefix) => `${prefix}*`)],
                      };
                  })
                : unregistered(root);
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
