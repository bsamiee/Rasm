import { dirname, posix } from 'node:path';
import { platform } from 'node:process';
import { escapeGlob } from '@nx/devkit';
import { BenchGate } from '@rasm/benchmark/gate';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Record, Result, Schema, Struct } from 'effect';
import { Metal } from '#/metal';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({ ...Struct.Record(['outputPath', 'productsDir'] as const, Schema.optionalKey(Schema.NonEmptyString)), ...Struct.Record(['manifests', 'includes', 'headers'] as const, Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey)), checks: Schema.Array(Schema.NonEmptyString) }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/metal.cfg',
    options: Options,
    technology: 'metal',
    nodes: (_missed, context) =>
        platform === 'darwin'
            ? Effect.gen(function* () {
                  const { options, workspaceRoot, glob, executor, resolveOutput, cacheRoot } = context;
                  const [environment, manifestGlobs, shaderGlobs] = yield* Effect.all([Metal.configuration, options.manifests === undefined ? glob(['**/Package.swift']) : Effect.succeed([options.manifests]), glob(options.checks)], { concurrency: 'unbounded' });
                  const manifests = Array.dedupe(manifestGlobs.flat()).toSorted();
                  const reader = yield* SwiftPackage.open({ workspaceRoot, manifests, cacheRoot });
                  const reads = yield* Effect.forEach(
                      manifests,
                      (file) =>
                          reader.read(file).pipe(
                              Effect.map(({ decoded, listings }) => Result.succeed({ file, decoded, listings })),
                              Effect.catchIf(Schema.is(SwiftPackage.NewerToolsError), (error) => Effect.succeed(Result.fail(error.message))),
                          ),
                      { concurrency: 'unbounded' },
                  );
                  const [packages, warnings] = Array.separate(reads);
                  const groups = Metal.groups(workspaceRoot, packages, { probes: Array.dedupe(shaderGlobs.flat()).toSorted(), includes: options.includes ?? [], headers: options.headers ?? [] }).filter(({ units }) => units.length > 0);
                  return (configFile: string) => {
                      const folder = NxWorkspace.normalizeRoot(dirname(configFile));
                      const ownerRoot = folder === '.config' ? '.' : folder;
                      const byRoot: Record.ReadonlyRecord<string, readonly (typeof groups)[number][]> = Array.groupBy(groups, (group) => group.root ?? ownerRoot);
                      const roots: Record.ReadonlyRecord<string, readonly (typeof groups)[number][]> = options.productsDir !== undefined && !(ownerRoot in byRoot) ? { ...byRoot, [ownerRoot]: [] } : byRoot;
                      const projects = Record.map(roots, (rootGroups, projectRoot) => {
                          const groupName = rootGroups.find((g) => g.name !== undefined)?.name;
                          const analysisGroups = rootGroups.flatMap(({ units, includes, headers }) => (Array.isReadonlyArrayNonEmpty(units) ? [{ units: [...units], includes: [...includes], headers: [...headers] }] : []));
                          const triggers = rootGroups.some(({ root }) => root !== undefined)
                              ? Array.fromNullishOr(
                                    NxWorkspace.ancestorsOrSelf(projectRoot)
                                        .map((at) => posix.join(at, 'Package.swift'))
                                        .find((at) => manifests.includes(at)),
                                )
                              : [];
                          const inputs = Array.dedupe([
                              Metal.version,
                              Metal.scope,
                              ...Metal.environment,
                              NxWorkspace.fileset(configFile),
                              ...triggers.filter(NxWorkspace.isWorkspacePath).map((e) => NxWorkspace.fileset(e)),
                              ...rootGroups.flatMap(({ units }) => units.filter(NxWorkspace.isWorkspacePath).map((e) => NxWorkspace.fileset(e))),
                              ...rootGroups
                                  .flatMap(Struct.get('headers'))
                                  .filter(NxWorkspace.isWorkspacePath)
                                  .flatMap((p) => (p.endsWith('/*') ? [posix.join('{workspaceRoot}', p), `!${posix.join('{workspaceRoot}', p)}.md`] : [posix.join('{workspaceRoot}', p)])),
                          ]);
                          return {
                              ...(groupName !== undefined && { name: groupName }),
                              targets: [
                                  ...(Array.isReadonlyArrayNonEmpty(analysisGroups)
                                      ? [
                                            {
                                                verb: 'check',
                                                tool: 'metal',
                                                technology: 'metal',
                                                target: {
                                                    executor: executor('analyze'),
                                                    cache: rootGroups.every((g) => Metal.cacheable(workspaceRoot, { config: configFile, group: g, environment })),
                                                    parallelism: false,
                                                    inputs,
                                                    options: { config: configFile, groups: analysisGroups, ...(triggers.length > 0 && { triggers }) },
                                                    metadata: { description: 'Runs Metal static analysis and LLVM AIR recursion checks over shader translation units' },
                                                },
                                            },
                                        ]
                                      : []),
                                  ...(projectRoot === ownerRoot && options.productsDir !== undefined
                                      ? [
                                            Plugin.bench(context, {
                                                tool: 'metal',
                                                technology: 'metal',
                                                description: 'Measures compiled Metal pipeline binary sizes via metal-tt and metal-objdump',
                                                inputs: [Metal.version, ...Metal.environment, NxWorkspace.fileset(configFile)],
                                                options: { productsDir: options.productsDir, ...(options.outputPath !== undefined && { outputDir: resolveOutput(options.outputPath, projectRoot) }) },
                                                configurations: BenchGate.configurations,
                                            }),
                                        ]
                                      : []),
                              ],
                          };
                      });
                      return {
                          projects,
                          warnings,
                          sources: Array.dedupe([escapeGlob(configFile), ...manifests.flatMap((file) => [escapeGlob(file), posix.join(escapeGlob(dirname(file)), 'Package@swift-*.swift')])]),
                          listings: Array.dedupe([...options.checks, ...packages.flatMap(Struct.get('listings')), ...groups.flatMap(Struct.get('headers')).filter(NxWorkspace.isWorkspacePath), ...(options.manifests === undefined ? ['**/Package.swift'] : [])]),
                          installed: reader.installed,
                          environment: Array.dedupe([...Metal.variables, ...SwiftPackage.environment]),
                      };
                  };
              })
            : (configFile: string) => ({ sources: [escapeGlob(configFile)] }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
