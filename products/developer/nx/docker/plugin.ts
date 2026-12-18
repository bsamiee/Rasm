import { existsSync, readFileSync } from 'node:fs';
import { join, posix, resolve } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { readModulePackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Filter, Match, Option, Record, Result, Schema, Struct } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCKFILE = 'pnpm-lock.yaml';
const CONTAINERFILE = /^(?:Containerfile|Dockerfile)$/v;

// --- [MODELS] --------------------------------------------------------------------------

const Strings = Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Versioned = Schema.Record(Schema.String, Schema.Struct({ version: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Snapshots = Schema.Record(Schema.String, Schema.Struct({ dependencies: Strings, optionalDependencies: Strings })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));

class PackageManifest extends Schema.Opaque<PackageManifest>()(Schema.Struct({ ...NxWorkspace.Dependencies.fields, nx: Schema.optionalKey(Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ docker: Schema.optionalKey(Schema.Struct({ images: Strings })) })) })) })) {}

const decodeLockfile = Schema.decodeUnknownOption(
    Schema.Struct({ importers: Schema.Record(Schema.String, Schema.Struct({ dependencies: Versioned, devDependencies: Versioned, optionalDependencies: Versioned })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))), snapshots: Schema.optionalKey(Snapshots), packages: Schema.optionalKey(Snapshots) }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const engineTarget = ({ verb, command, description, example = [], dependsOn }: { readonly verb: string; readonly command: readonly string[]; readonly description: string; readonly example?: readonly string[]; readonly dependsOn?: readonly string[] }): Plugin['TargetRow'] => ({
    verb,
    technology: 'docker',
    target: { executor: 'nx:run-commands', options: { command }, inputs: [], ...(dependsOn !== undefined && { dependsOn: [...dependsOn] }), metadata: { description, help: Plugin.help(`${command.join(' ')} --help`, ...example) } },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `{nx.json,${LOCKFILE},**/Dockerfile,**/Containerfile}`,
    options: Schema.Struct({ clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))) }),
    nodes: (_missed, context) => {
        const hasPnpmLock = context.configFiles.includes(LOCKFILE);
        const hasNxJson = context.configFiles.includes('nx.json');
        const clients = new Set(context.options.clients);
        const serveTarget = context.targetName('serve');
        const testTarget = context.targetName('test');
        const installTarget = context.targetName('install');
        const serveDep = { projects: ['docker'], target: serveTarget };
        const dockerfilesByRoot = Array.groupBy(context.configFiles.filter((file) => CONTAINERFILE.test(posix.basename(file))).toSorted(), (file) => NxWorkspace.normalizeRoot(posix.dirname(file)));
        const engine = Array.findFirst(
            [
                {
                    at: context.env('COLIMA_HOME'),
                    starts: true,
                    project: {
                        targets: [
                            engineTarget({ verb: 'serve', command: ['colima', 'start'], example: ['--verbose'], description: 'Starts the workspace Colima VM from its template, or leaves the running VM in place' }),
                            engineTarget({ verb: 'upgrade', command: ['colima', 'update'], dependsOn: [serveTarget], description: 'Updates the container runtime in the workspace Colima VM' }),
                        ],
                        clean: {
                            commands: [{ command: ['docker', 'system', 'prune', '--all', '--force'], when: ['colima', 'status'] }],
                            configurations: { cache: { commands: [['colima', 'delete', '--data', '--force'], ...Option.toArray(context.env('COLIMA_CACHE_HOME')).map(() => ['colima', 'prune', '--force'] as const)] } },
                            metadata: {
                                description: 'Prunes unused images, build cache, stopped containers, and networks of a running workspace VM, leaving a stopped VM untouched, or under the cache configuration deletes the workspace VM with its data and prunes the downloads COLIMA_CACHE_HOME names',
                                help: Plugin.help('colima delete --help'),
                            },
                        } satisfies Plugin['CleanContribution'],
                    },
                },
                { at: Option.map(context.env('CACHE_DIR'), (at) => join(at, 'docker')), starts: false, project: { targets: [engineTarget({ verb: 'serve', command: ['docker', 'version'], description: 'Confirms the Docker Engine at DOCKER_HOST or the default socket answers, with docker version' })] } },
            ],
            ({ at, starts, project }) =>
                at.pipe(
                    Option.map((held) => context.relativize(resolve(context.workspaceRoot, held))),
                    Option.filter((root) => NxWorkspace.isContained(root) && root !== '.'),
                    Option.map((root) => ({ starts, projects: { [root]: { name: 'docker', metadata: { technologies: ['docker'] }, ...project } } })),
                ),
        );
        const engineProjects = Option.match(engine, { onNone: Record.empty<string, Plugin['ProjectDefinition']>, onSome: Struct.get('projects') });
        const started = Option.exists(engine, Struct.get('starts'));
        const hasImages = (manifest: Option.Option<PackageManifest>) => Option.exists(manifest, (stated) => !Record.isEmptyRecord(stated.nx?.metadata?.docker?.images ?? {}));
        const upgradeRow = ({ manifest, dockerfiles }: { readonly manifest?: string; readonly dockerfiles: readonly string[] }): Plugin['TargetRow'] =>
            context.upgrade({
                options: { commands: [{ executor: context.executor('upgrade'), options: { ...(manifest !== undefined && { manifest }), dockerfiles } }] },
                inputs: [...(manifest === undefined ? [] : [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }]), ...dockerfiles.map((dockerfile) => NxWorkspace.fileset(dockerfile))],
                description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag',
                help: 'regctl tag ls --help',
            });
        const emitRoots = (
            roots: readonly string[],
            { consumers, tested }: { readonly consumers: ReadonlySet<string>; readonly tested: ReadonlySet<string> },
            extra: { readonly file: string; readonly projects?: Record.ReadonlyRecord<string, Plugin['ProjectDefinition']>; readonly listings?: readonly string[]; readonly installed?: readonly string[]; readonly environment: readonly string[] },
        ): Plugin['NodeResult'] => {
            const analyzed = roots.map((root) => {
                const manifest = posix.join(root, 'package.json');
                const needsEngine = consumers.has(root);
                const images = hasImages(context.readJson(manifest, PackageManifest));
                const dir = join(context.workspaceRoot, root);
                const declared = needsEngine ? context.readDeclaredTargets(root) : {};
                const targets: readonly Plugin['TargetRow'][] = [
                    ...(needsEngine && (tested.has(root) || testTarget in declared || Plugin.hasConfig(dir, 'vitest') || Plugin.hasConfig(dir, 'playwright')) ? [{ verb: 'test', technology: null, target: { dependsOn: ['...', serveDep] } }] : []),
                    ...(needsEngine && (installTarget in declared || existsSync(join(dir, 'Pulumi.json'))) ? [{ verb: 'install', technology: null, target: { dependsOn: ['...', serveDep] } }] : []),
                    ...(images ? [upgradeRow({ manifest, dockerfiles: dockerfilesByRoot[root] ?? [] })] : []),
                ];
                return { root, manifest, needsEngine, images, targets };
            });
            const consumerRoots = analyzed.filter(Struct.get('needsEngine')).map(Struct.get('root'));
            const imageRoots = analyzed.filter(Struct.get('images')).map(Struct.get('root'));
            return {
                projects: { ...extra.projects, ...Record.fromEntries(analyzed.filter(({ targets }) => targets.length > 0).map(({ root, targets }) => [root, { targets }] as const)) },
                sources: Array.dedupe([extra.file, ...analyzed.map(Struct.get('manifest')), ...consumerRoots.map((root) => posix.join(root, 'project.json'))].map(escapeGlob)),
                listings: [...(extra.listings ?? []), ...consumerRoots.map((root) => posix.join(escapeGlob(root), '{project.json,Pulumi.json,vitest.config.*,playwright.config.*}')), ...imageRoots.map((root) => posix.join(escapeGlob(root), '{Dockerfile,Containerfile}'))],
                ...(extra.installed !== undefined && { installed: extra.installed }),
                environment: extra.environment,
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
                    const unreached = { consumers: new Set<string>(), tested: new Set<string>() };
                    const reach = started
                        ? Option.match(lock, {
                              onNone: () => unreached,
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
                                      .filter((key) => {
                                          const base = key.split('(')[0] ?? key;
                                          const atIdx = base.lastIndexOf('@');
                                          return clients.has(atIdx > 0 ? base.slice(0, atIdx) : base);
                                      })
                                      .map((key) => `snap:${key}`);
                                  const reaching = new Set(Reach(nodes, edges).reach(seeds, 'incoming'));
                                  const reaches = (imp: string, held: Record.ReadonlyRecord<string, { readonly version: string }>) => Record.toEntries(held).some(([name, { version }]) => clients.has(name) || reaching.has(targetOf(imp, name, version)));
                                  const tested = importers.filter(([imp, { devDependencies }]) => reaches(imp, devDependencies)).map(([imp]) => imp);
                                  const running = importers.filter(([imp, { dependencies, optionalDependencies }]) => reaching.has(`imp:${imp}`) || reaches(imp, { ...dependencies, ...optionalDependencies })).map(([imp]) => imp);
                                  return { consumers: new Set([...running, ...tested]), tested: new Set(tested) };
                              },
                          })
                        : unreached;
                    const roots = Option.match(lock, { onNone: Array.empty<string>, onSome: (parsed) => Record.keys(parsed.importers).map(NxWorkspace.normalizeRoot).filter(context.isProject) });
                    return emitRoots(roots, reach, { file: at, environment: ['COLIMA_HOME', 'CACHE_DIR'] });
                }),
                Match.when('nx.json', (at) =>
                    hasPnpmLock
                        ? { projects: engineProjects, sources: [at], listings: [LOCKFILE], environment: ['COLIMA_HOME', 'COLIMA_CACHE_HOME', 'CACHE_DIR'] }
                        : Effect.map(context.glob(['**/package.json'], ['**/node_modules/**']), ([manifests = []]) => {
                              const roots = manifests.map((manifest) => NxWorkspace.normalizeRoot(posix.dirname(manifest))).filter(context.isProject);
                              const probed = started
                                  ? roots.map((root) => {
                                        const manifest = context.readJson(posix.join(root, 'package.json'), PackageManifest);
                                        const reach = (collection: 'dependencies' | 'devDependencies') => {
                                            const names = Option.match(manifest, { onNone: Array.empty, onSome: (stated) => NxWorkspace.Dependencies.names(stated, [collection]) });
                                            const direct = names.some((name) => clients.has(name));
                                            const resolved = direct ? [] : names.flatMap((name) => Option.toArray(Option.liftThrowable(readModulePackageJson)(name, [join(context.workspaceRoot, root)])));
                                            return { matched: direct || resolved.some(({ packageJson }) => Record.keys(packageJson.dependencies ?? {}).some((name) => clients.has(name))), installed: resolved.map(Struct.get('path')) };
                                        };
                                        const running = reach('dependencies');
                                        const tested = reach('devDependencies');
                                        return { root, matched: running.matched || tested.matched, tested: tested.matched, installed: [...running.installed, ...tested.installed] };
                                    })
                                  : [];
                              return emitRoots(
                                  roots,
                                  { consumers: new Set(probed.filter(Struct.get('matched')).map(Struct.get('root'))), tested: new Set(probed.filter(Struct.get('tested')).map(Struct.get('root'))) },
                                  { file: at, projects: engineProjects, listings: [LOCKFILE, '**/package.json'], installed: Array.dedupe(probed.flatMap(Struct.get('installed'))), environment: ['COLIMA_HOME', 'COLIMA_CACHE_HOME', 'CACHE_DIR'] },
                              );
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
