import { basename, dirname, isAbsolute, join, parse, posix } from 'node:path';
import { env } from 'node:process';
import { readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { infer, type Workspace } from '@rasm/nx/inference';
import { Array, Cause, Effect, Option, Record, Struct } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import type { evaluate } from '#/worker';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ workspaceRoot, options: { outputPath }, isProject, load, relativize, findPackages }: Workspace, file: string) {
    const { suite, loaded } = yield* load<typeof evaluate>(file, {});
    if (suite === undefined) {
        return { suites: [], installed: findPackages(file, ['vite']).installed, sources: loaded };
    }
    const projects = yield* Effect.forEach(suite.listed || isProject(dirname(file)) ? suite.projects : [], ({ base, ...project }) => {
        const home = relativize(base);
        const folders = suite.listed ? ancestorDirectories(posix.join(home, 'package.json')) : [dirname(file)];
        const owner = Effect.fromOption(Array.findFirst(folders, isProject), () => new Cause.UnknownError(base, `${file} declares a project under ${home}, which no project root holds`));
        return Effect.map(owner, (root) => ({ ...project, root, home, folders, setup: project.setup.map(relativize) }));
    });
    const grouped = Array.groupBy(projects, Struct.get('root'));
    const shared = Record.size(grouped) === 1 ? [...(outputPath === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [];
    const triggers = suite.triggers.map((glob) => (isAbsolute(glob) ? relativize(glob) : glob)).filter(isContainedRelativePath);
    const roots = new Map(Array.difference(Record.keys(grouped), ancestorDirectories(file)).map((root) => [root, root] as const));
    const suites = Record.collect(grouped, (root, group) => {
        const own = loaded.filter((at) => (findProjectForPath(at, roots) ?? root) === root);
        const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
        const homes = group.map(Struct.get('home')).filter((home) => home !== root && isContainedRelativePath(home));
        const written = Array.dedupe([...Array.fromNullishOr(outputPath), ...[...group.flatMap(Struct.get('written')), ...shared].map(relativize)]).filter(isContainedRelativePath);
        return {
            root,
            projects: Array.dedupe(group.map(Struct.get('project'))),
            providers: Array.dedupe(group.flatMap(Struct.get('providers'))),
            folders: [root, ...setup.map(posix.dirname)],
            loaded: Array.dedupe([...own, ...setup]),
            globs: Array.dedupe([...homes.map((home) => posix.join(home, '**/*')), ...triggers]).map((at) => posix.join('{workspaceRoot}', at)),
            outputs: written.filter((at) => Array.isReadonlyArrayEmpty(Array.intersection(written, ancestorDirectories(at)))).map((at) => posix.join('{workspaceRoot}', at)),
            packages: findPackages(file, ['vitest'], own).packages,
        };
    });
    const workspaces = suite.listed ? buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at))).positive : [];
    const manifests = ['.', dirname(file), ...projects.flatMap(Struct.get('folders'))].flatMap((at) => [posix.join(at, 'package.json'), posix.join(at, 'project.json')]);
    return {
        suites,
        installed: findPackages(file, ['vitest', 'vite'], loaded).installed,
        sources: Array.dedupe([...loaded, 'pnpm-workspace.yaml', 'lerna.json', ...workspaces, ...manifests]),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/{vite,vitest}.config.{js,mjs,ts,cjs,mts,cts}', function* (files, workspace) {
    return yield* workspace.forEach(
        files.filter((file) => parse(file).name === 'vitest.config' || !files.some((other) => dirname(other) === dirname(file) && parse(other).name === 'vitest.config')),
        Effect.fnUntraced(function* (file) {
            const { suites } = yield* workspace.memoize(file, read(workspace, file), () => Effect.succeed(Array.fromNullishOr(env['NODE_ENV'])));
            const tested = yield* Effect.forEach(
                suites,
                Effect.fnUntraced(function* ({ root, projects, providers, globs, outputs, ...config }) {
                    const target = {
                        ...(providers.length > 0 && { executor: 'browser' }),
                        options: { config: file, projects, ...(workspace.options.outputPath !== undefined && { attachmentsDir: posix.join(workspace.options.outputPath, 'attachments') }) },
                        dependsOn: ['codegen--*', '^codegen--*'],
                        cache: true,
                        inputs: ['default', ...globs, ...(yield* workspace.configInputs(root, config)), 'platform', { env: 'NODE_ENV' }],
                        outputs,
                        metadata: {
                            description: 'Runs every Vitest project of the suite with vitest run, a suite without a browser provider in one run with every other such suite of the configuration the same nx run tests, as a batch holds every other Nx task until it ends',
                            help: { command: `${workspace.exec} vitest run --help`, example: { args: ['--reporter', 'verbose'] } },
                        },
                    };
                    return { root, ...(providers.length > 0 && { tags: ['host:browser'] }), metadata: { technologies: ['vitest', ...providers] }, targets: { 'test--vitest': target } };
                }),
            );
            const clean = {
                configurations: { cache: { commands: [['vitest', '--clearCache', '--config', basename(file)]], cwd: dirname(file) } },
                metadata: { description: `Under configuration cache, empties every Vitest cache of ${file} with vitest --clearCache`, help: { command: `${workspace.exec} vitest --help`, example: { args: ['--clearCache'] } } },
            };
            const owner = Option.filter(Array.findFirst(ancestorDirectories(file), workspace.isProject), () => suites.length > 0);
            const cleaned = Option.toArray(owner).map((root) => ({ root, metadata: { technologies: ['vitest'] }, targets: { 'clean--vitest': clean } }));
            return { projects: Record.union(Record.fromIterableBy(tested, Struct.get('root')), Record.fromIterableBy(cleaned, Struct.get('root')), (suite, { targets }) => ({ ...suite, targets: { ...suite.targets, ...targets } })) };
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
