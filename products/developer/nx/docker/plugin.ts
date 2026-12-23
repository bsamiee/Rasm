import { readFileSync } from 'node:fs';
import { dirname, join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { getLockFileName, readModulePackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Effect, Filter, Function, Match, Option, Record, Result, Schema, Struct } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const LOCKFILE = getLockFileName('pnpm');
const CONTAINERFILE = /^(?:Containerfile|Dockerfile)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Strings = Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Versioned = Schema.Record(Schema.String, Schema.Struct({ version: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Snapshots = Schema.Record(Schema.String, Schema.Struct({ dependencies: Strings, optionalDependencies: Strings })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));

const PackageManifest = Schema.Struct({ ...WorkspaceDependencies.fields, nx: Schema.optionalKey(Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ docker: Schema.optionalKey(Schema.Struct({ images: Strings })) })) })) });

const decodeLockfile = Schema.decodeUnknownOption(
    Schema.Struct({ importers: Schema.Record(Schema.String, Schema.Struct({ dependencies: Versioned, devDependencies: Versioned, optionalDependencies: Versioned })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))), snapshots: Schema.optionalKey(Snapshots), packages: Schema.optionalKey(Snapshots) }),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `{nx.json,${LOCKFILE},**/Dockerfile,**/Containerfile}`,
    options: Schema.Struct({ clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))) }),
    nodes: (_missed, context) => {
        const hasPnpmLock = context.configFiles.includes(LOCKFILE);
        const hasNxJson = context.configFiles.includes('nx.json');
        const clients = new Set(context.options.clients);
        const dockerfilesByRoot = Array.groupBy(context.configFiles.filter((file) => CONTAINERFILE.test(posix.basename(file))).toSorted(), (file) => NxWorkspace.normalizeRoot(posix.dirname(file)));
        const hasImages = (manifest: Option.Option<typeof PackageManifest.Type>) => Option.exists(manifest, (stated) => !Record.isEmptyRecord(stated.nx?.metadata?.docker?.images ?? {}));
        const upgradeRow = ({ manifest, dockerfiles }: { readonly manifest?: string; readonly dockerfiles: readonly string[] }): Plugin['TargetRow'] =>
            context.upgrade({
                options: { commands: [{ executor: context.executor('upgrade'), options: { ...(manifest !== undefined && { manifest }), dockerfiles } }] },
                inputs: [...(manifest === undefined ? [] : [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }]), ...dockerfiles.map((dockerfile) => NxWorkspace.fileset(dockerfile))],
                description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag',
                help: 'regctl tag ls --help',
            });
        const emitRoots = (roots: readonly string[], consumers: ReadonlySet<string>, { file, listings = [], ...trackers }: { readonly file: string } & Pick<Plugin['NodeResult'], 'listings' | 'installed'>): Plugin['NodeResult'] => {
            const analyzed = roots.map((root) => {
                const manifest = posix.join(root, 'package.json');
                const images = hasImages(context.readJson(manifest, PackageManifest));
                const targets: readonly Plugin['TargetRow'][] = [
                    ...(consumers.has(root) ? ['test', 'explore', 'bench'].map((verb): Plugin['TargetRow'] => ({ verb, technology: null, channels: ['containers'], target: {} })) : []),
                    ...(images ? [upgradeRow({ manifest, dockerfiles: dockerfilesByRoot[root] ?? [] })] : []),
                ];
                return { root, manifest, images, targets };
            });
            return {
                ...trackers,
                projects: Record.fromEntries(analyzed.filter(({ targets }) => targets.length > 0).map(({ root, targets }) => [root, { targets }] as const)),
                sources: Array.dedupe([file, ...analyzed.map(Struct.get('manifest'))].map(escapeGlob)),
                listings: [...listings, ...analyzed.filter(Struct.get('images')).map(({ root }) => posix.join(escapeGlob(root), '{Dockerfile,Containerfile}'))],
            };
        };
        return (file) =>
            Match.value(file).pipe(
                Match.when(LOCKFILE, (at) => {
                    const lock = Result.try(() => readFileSync(join(context.workspaceRoot, at), 'utf-8')).pipe(
                        Result.flatMap(Yaml.parseAll),
                        Result.getSuccess,
                        Option.flatMap((docs) => Array.last(Array.filterMap(docs, Filter.fromPredicateOption(decodeLockfile)))),
                    );
                    const consumers = Option.match(lock, {
                        onNone: () => new Set<string>(),
                        onSome: (parsed) => {
                            const snaps = parsed.snapshots ?? parsed.packages ?? {};
                            const snapKey = (name: string, version: string) => (version in snaps ? version : `${name}@${version}`);
                            const targetOf = (imp: string, name: string, version: string) => (version.startsWith('link:') ? `imp:${NxWorkspace.normalizeRoot(posix.join(imp, version.slice('link:'.length)))}` : `snap:${snapKey(name, version)}`);
                            const importers = Record.toEntries(parsed.importers).map(([root, entry]) => [NxWorkspace.normalizeRoot(root), entry] as const);
                            const nodes = [...importers.map(([root]) => `imp:${root}`), ...Record.keys(snaps).map((key) => `snap:${key}`)];
                            const edges = [
                                ...importers.flatMap(([imp, { dependencies, optionalDependencies }]) => Record.collect({ ...dependencies, ...optionalDependencies }, (name, { version }) => [`imp:${imp}`, targetOf(imp, name, version)] as const)),
                                ...Record.toEntries(snaps).flatMap(([snap, { dependencies, optionalDependencies }]) => Record.collect({ ...dependencies, ...optionalDependencies }, (name, version) => [`snap:${snap}`, `snap:${snapKey(name, version)}`] as const)),
                            ];
                            const seeds = Record.keys(snaps)
                                .filter((key) => context.options.clients.some((name) => key.startsWith(`${name}@`)))
                                .map((key) => `snap:${key}`);
                            const reaching = new Set(Reach(nodes, edges).reach(seeds, 'incoming'));
                            return new Set(
                                importers.filter(([imp, { dependencies, devDependencies, optionalDependencies }]) => Record.toEntries({ ...dependencies, ...devDependencies, ...optionalDependencies }).some(([name, { version }]) => clients.has(name) || reaching.has(targetOf(imp, name, version)))).map(([imp]) => imp),
                            );
                        },
                    });
                    const roots = Option.match(lock, { onNone: Array.empty<string>, onSome: (parsed) => Record.keys(parsed.importers).map(NxWorkspace.normalizeRoot).filter(context.isProject) });
                    return emitRoots(roots, consumers, { file: at });
                }),
                Match.when('nx.json', (at) =>
                    hasPnpmLock
                        ? { listings: [LOCKFILE], sources: [at] }
                        : Effect.map(context.glob(['**/package.json'], ['**/node_modules/**']), ([manifests = []]) => {
                              const roots = manifests.map((manifest) => NxWorkspace.normalizeRoot(posix.dirname(manifest))).filter(context.isProject);
                              const installed = new Map<string, ReturnType<typeof readModulePackageJson>>();
                              const dependencies = (dir: string, names: readonly string[]) => {
                                  const direct = names.some((name) => clients.has(name));
                                  const packages = direct ? [] : names.flatMap((name) => Option.toArray(Option.liftThrowable(readModulePackageJson)(name, [dir]))).map((entry) => installed.getOrInsert(entry.path, entry));
                                  return { direct, packages };
                              };
                              const production = Function.memoize(({ path, packageJson }: ReturnType<typeof readModulePackageJson>) => dependencies(dirname(path), Record.keys({ ...packageJson.dependencies, ...packageJson.optionalDependencies })));
                              const consumers = new Set(
                                  roots.filter((root) =>
                                      Option.exists(context.readJson(posix.join(root, 'package.json'), PackageManifest), (manifest) => {
                                          const { direct, packages } = dependencies(join(context.workspaceRoot, root), WorkspaceDependencies.names(manifest, ['dependencies', 'devDependencies', 'optionalDependencies']));
                                          return direct || Reach.from(packages, (entry) => production(entry).packages).some((entry) => clients.has(entry.packageJson.name) || production(entry).direct);
                                      }),
                                  ),
                              );
                              return emitRoots(roots, consumers, { file: at, listings: [LOCKFILE, '**/package.json'], installed: [...installed.keys()] });
                          }),
                ),
                Match.when(
                    (at) => !context.isProject(NxWorkspace.normalizeRoot(posix.dirname(at))),
                    (at) => context.unregistered(NxWorkspace.normalizeRoot(posix.dirname(at)), [escapeGlob(at)]),
                ),
                Match.orElse((at) => {
                    const root = NxWorkspace.normalizeRoot(posix.dirname(at));
                    const manifest = posix.join(root, 'package.json');
                    const dockerfiles = dockerfilesByRoot[root] ?? [];
                    const emits = ((!hasPnpmLock && !hasNxJson) || !hasImages(context.readJson(manifest, PackageManifest))) && at === dockerfiles[0];
                    return { ...(emits && { projects: { [root]: { targets: [upgradeRow({ dockerfiles })] } } }), sources: Array.dedupe([at, manifest].map(escapeGlob)), listings: [posix.join(escapeGlob(root), '{Dockerfile,Containerfile}')] };
                }),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
