import { existsSync, globSync, realpathSync, statSync } from 'node:fs';
import { extname, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Record, Result, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const HEADERS = '*.{h,hh,hpp,hxx,h++,hp,H,def,inc,inl,ipp,tpp}';
const INCLUDE_ENVIRONMENT = ['CPATH', 'CPLUS_INCLUDE_PATH'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ ...Struct.Record(['includes', 'headers'] as const, NxWorkspace.listOf(Schema.NonEmptyString)), manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed(['**/Package.swift']))), checks: Schema.Array(Schema.NonEmptyString) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/metal.cfg',
    options: Options,
    technology: 'metal',
    nodes: (_missed, context) =>
        platform === 'darwin'
            ? Effect.gen(function* () {
                  const { options, workspaceRoot, glob, executor, cacheRoot } = context;
                  const { includes } = options;
                  const [manifestGlobs, shaderGlobs] = yield* Effect.all([glob(options.manifests), glob(options.checks)], { concurrency: 'unbounded' });
                  const manifests = manifestGlobs.flat();
                  const reader = yield* SwiftPackage.open({ workspaceRoot, manifests, cacheRoot });
                  const reads = yield* Effect.forEach(
                      manifests,
                      (file) =>
                          reader.read(file).pipe(
                              Effect.map(({ decoded, listings }) => Result.succeed({ ...decoded, listings })),
                              Effect.catchReason('NxError', 'Unsupported', (_, error) => Effect.succeed(Result.fail(error.message))),
                          ),
                      { concurrency: 'unbounded' },
                  );
                  const [packages, warnings] = Array.separate(reads);
                  const byRoot = new Map(
                      packages.map(({ file, folder, localDependencies, ...held }) => {
                          const targets = new Map(held.targets.map((target) => [target.name, { ...target, file, metal: posix.join(target.at, 'Metal') }] as const));
                          const named = (names: readonly string[]) => names.flatMap((name) => Array.fromNullishOr(targets.get(name)));
                          const products = new Map(held.products.map((product) => [product.name, named(product.targets)] as const));
                          return [resolve(workspaceRoot, folder), { targets, named, products, locals: localDependencies }] as const;
                      }),
                  );
                  const dependencies = new Map(
                      byRoot.values().flatMap(({ targets, named, locals }) => {
                          const imports = locals.flatMap(({ key, path }) => Array.fromNullishOr(byRoot.get(path)).map(({ products }) => ({ key, products })));
                          return targets.values().map((target) => {
                              const linked = target.productDependencies.flatMap(({ used, owner }) => imports.flatMap(({ key, products }) => (owner === null || owner.toLowerCase() === key ? (products.get(used) ?? []) : [])));
                              return [target, [...named(target.targetDependencies), ...linked]] as const;
                          });
                      }),
                  );
                  const targets = [...dependencies.keys()];
                  const direct = (target: (typeof targets)[number]) => dependencies.get(target) ?? [];
                  const isNative = ({ headerRoot }: (typeof targets)[number]) => headerRoot !== undefined;
                  const libraries = targets
                      .filter(({ targetDependencies, productDependencies }) => [...targetDependencies, ...productDependencies.map(Struct.get('used'))].includes('MetalShaderPlugin'))
                      .map((entry) => {
                          const reachable = Reach.from([entry], direct);
                          const imported = reachable.filter((dep) => dep !== entry && dep.moduleType === 'SwiftTarget' && statSync(join(workspaceRoot, dep.metal), { throwIfNoEntry: false })?.isDirectory() === true);
                          const inherited = new Set(imported.flatMap(direct).filter(isNative));
                          const linked = direct(entry).filter((dep) => isNative(dep) && !inherited.has(dep));
                          const native = [entry, ...Reach.from([...linked, ...inherited], direct)].filter(isNative);
                          const declared = entry.sources.filter((at) => extname(at) === '.metal').map((at) => posix.join(entry.at, at));
                          const found = [entry.metal, ...linked.map(Struct.get('at'))].flatMap((at) => globSync('**/*.metal', { cwd: join(workspaceRoot, at) }).map((unit) => posix.join(at, unit)));
                          const owned = new Set([entry.metal, ...declared.map((at) => posix.dirname(at)), ...native.flatMap(({ headerRoot }) => Array.fromNullishOr(headerRoot)), ...imported.map(Struct.get('metal'))]);
                          const searched = Array.dedupe([...owned, ...native.flatMap(Struct.get('searchPaths')), ...(native.length > 0 ? includes : [])]);
                          return {
                              name: entry.name,
                              root: entry.at,
                              units: Array.dedupe([...found, ...declared]).toSorted(),
                              includes: searched,
                              pkgConfig: Array.dedupe(reachable.flatMap(Struct.get('pkgConfig'))),
                              manifests: reachable.map(Struct.get('file')),
                              headers: searched.map((at) => posix.join(escapeGlob(at), !owned.has(at) && owned.values().some((held) => NxWorkspace.isContained(posix.relative(at, held))) ? '' : '**', HEADERS)),
                          };
                      });
                  const loose = [...new Set(shaderGlobs.flat()).difference(new Set(libraries.flatMap(Struct.get('units'))))];
                  const groups = [...libraries, { name: undefined, root: undefined, units: loose, includes, pkgConfig: [], manifests: [], headers: [...options.headers, ...loose.map((unit) => posix.join(escapeGlob(posix.dirname(unit)), '**', HEADERS))] }].filter(({ units }) => units.length > 0);
                  const redirected = INCLUDE_ENVIRONMENT.some((name) => Option.isSome(context.env(name)));
                  const checkout = realpathSync(workspaceRoot);
                  return (configFile: string) => {
                      const folder = NxWorkspace.normalizeRoot(posix.dirname(configFile));
                      const ownerRoot = folder === '.config' ? '.' : folder;
                      const projects = Record.map(
                          Array.groupBy(groups, ({ root = ownerRoot }) => root),
                          (members) => {
                              const name = members.find((group) => group.name !== undefined)?.name;
                              return {
                                  ...(name !== undefined && { name }),
                                  targets: [
                                      {
                                          verb: 'check',
                                          merge: true,
                                          technology: 'metal',
                                          target: {
                                              executor: executor('analyze'),
                                              weight: context.cores,
                                              cache:
                                                  !redirected &&
                                                  [configFile, ...members.flatMap((group) => [...group.units, ...group.includes])].every((file) => {
                                                      const at = resolve(checkout, file);
                                                      return NxWorkspace.isContained(relative(checkout, existsSync(at) ? realpathSync(at) : at));
                                                  }),
                                              inputs: [
                                                  { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
                                                  { env: 'MACOSX_DEPLOYMENT_TARGET' },
                                                  ...members.flatMap(({ pkgConfig }) => pkgConfig.map((library) => ({ runtime: ['--modversion', '--cflags'].map((option) => ['pkg-config', option, library].map(quoteShellArg).join(' ')).join(' && ') }))),
                                                  ...[configFile, ...members.flatMap(Struct.get('units'))].map((at) => NxWorkspace.fileset(at)),
                                                  ...[...members.flatMap((group) => group.manifests.flatMap(SwiftPackage.manifestSources)), ...members.flatMap(Struct.get('headers')).filter(NxWorkspace.isWorkspacePath)].map((pattern) => posix.join('{workspaceRoot}', pattern)),
                                              ],
                                              options: { config: configFile, groups: members.map(Struct.pick(['units', 'includes', 'pkgConfig'])) },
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
                          sources: [escapeGlob(configFile), ...manifests.flatMap(SwiftPackage.manifestSources)],
                          listings: [...options.manifests, ...options.checks, ...packages.flatMap(Struct.get('listings'))],
                          installed: reader.installed,
                          environment: [...INCLUDE_ENVIRONMENT, ...SwiftPackage.environment],
                      };
                  };
              })
            : (configFile: string) => ({ sources: [escapeGlob(configFile)] }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
