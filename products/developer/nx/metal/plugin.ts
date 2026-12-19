import { dirname, posix } from 'node:path';
import { platform } from 'node:process';
import { escapeGlob } from '@nx/devkit';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Record, Result, Schema, Struct } from 'effect';
import { Metal } from '#/metal';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ ...Struct.Record(['manifests', 'includes', 'headers'] as const, Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey)), checks: Schema.Array(Schema.NonEmptyString) })) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/metal.cfg',
    options: Options,
    technology: 'metal',
    nodes: (_missed, context) =>
        platform === 'darwin'
            ? Effect.gen(function* () {
                  const { options, workspaceRoot, glob, executor, cacheRoot } = context;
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
                  const groups = Metal.groups(workspaceRoot, packages, { probes: shaderGlobs.flat(), includes: options.includes ?? [], headers: options.headers ?? [] });
                  const sources = (file: string) => (manifests.includes(file) ? SwiftPackage.manifestSources(file) : [escapeGlob(file)]);
                  return (configFile: string) => {
                      const folder = NxWorkspace.normalizeRoot(dirname(configFile));
                      const ownerRoot = folder === '.config' ? '.' : folder;
                      const projects = Record.map(
                          Array.groupBy(groups, (group) => group.root ?? ownerRoot),
                          (rootGroups) => {
                              const name = rootGroups.find((g) => g.name !== undefined)?.name;
                              const inputs = Array.dedupe([
                                  ...Metal.inputs(rootGroups),
                                  NxWorkspace.fileset(configFile),
                                  ...rootGroups
                                      .flatMap(Struct.get('manifests'))
                                      .filter(NxWorkspace.isWorkspacePath)
                                      .flatMap(sources)
                                      .map((p) => posix.join('{workspaceRoot}', p)),
                                  ...rootGroups
                                      .flatMap(Struct.get('units'))
                                      .filter(NxWorkspace.isWorkspacePath)
                                      .map((e) => NxWorkspace.fileset(e)),
                                  ...rootGroups
                                      .flatMap(Struct.get('headers'))
                                      .filter(NxWorkspace.isWorkspacePath)
                                      .flatMap((p) => (p.endsWith('/*') ? [posix.join('{workspaceRoot}', p), `!${posix.join('{workspaceRoot}', p)}.md`] : [posix.join('{workspaceRoot}', p)])),
                              ]);
                              return {
                                  ...(name !== undefined && { name }),
                                  targets: [
                                      {
                                          verb: 'check',
                                          tool: 'metal',
                                          technology: 'metal',
                                          target: {
                                              executor: executor('analyze'),
                                              weight: context.cores,
                                              cache: rootGroups.every((group) => Metal.cacheable(workspaceRoot, { config: configFile, group, environment })),
                                              parallelism: false,
                                              inputs,
                                              options: { config: configFile, groups: Array.map(rootGroups, Struct.pick(['units', 'includes', 'pkgConfig'])) },
                                              metadata: { description: 'Runs Metal static analysis and LLVM AIR recursion checks over shader translation units' },
                                          },
                                      },
                                  ],
                              };
                          },
                      );
                      return {
                          projects,
                          warnings,
                          sources: [
                              escapeGlob(configFile),
                              ...Array.dedupe([...manifests, ...groups.flatMap(Struct.get('manifests'))])
                                  .filter(NxWorkspace.isWorkspacePath)
                                  .flatMap(sources),
                          ],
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
