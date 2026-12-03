import { createRequire } from 'node:module';
import { dirname, isAbsolute, join, posix } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { inside, isWorkspacePath } from '@rasm/nx/files';
import type { Workspace } from '@rasm/nx/inference';
import { Array, Cause, Effect, Record, Result, Schema, Struct } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';

// --- [MODELS] --------------------------------------------------------------------------

const Config = Schema.Struct({
    loaded: Schema.Array(Schema.String),
    suite: Schema.Struct({
        attachmentsDir: Schema.String,
        reports: Schema.Array(Schema.String),
        triggers: Schema.Array(Schema.String),
        listed: Schema.Boolean,
        projects: Schema.Array(Schema.Struct({ project: Schema.String, base: Schema.String, setup: Schema.Array(Schema.String), written: Schema.Array(Schema.String), providers: Schema.Array(Schema.String) })),
    }).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const require = createRequire(import.meta.url);

const read = Effect.fnUntraced(function* ({ workspaceRoot, isProject, load, relativize, findPackages }: Workspace, file: string, outputPath: string | undefined) {
    const { suite, loaded } = yield* load(require.resolve('#/worker'), file, Config);
    if (suite === undefined) {
        return { suites: [], installed: findPackages(file, ['vite']).installed, sources: loaded };
    }
    const projects = yield* Effect.forEach(suite.listed || isProject(dirname(file)) ? suite.projects : [], ({ base, ...project }) => {
        const home = relativize(base);
        const folders = suite.listed ? ancestorDirectories(posix.join(home, 'package.json')) : [dirname(file)];
        const owner = Effect.fromOption(Array.findFirst(folders, isProject), () => new Cause.UnknownError(base, `${file} declares a project under ${home}, which no project root holds`));
        return Effect.map(owner, (root) => ({ ...project, root, home, folders, setup: project.setup.map(relativize).filter(isWorkspacePath) }));
    });
    const grouped = Array.groupBy(projects, Struct.get('root'));
    const shared = Record.size(grouped) === 1 ? [...(outputPath === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [];
    const triggers = suite.triggers.map((glob) => (isAbsolute(glob) ? relativize(glob) : glob)).filter(inside('.'));
    const roots = new Map(Array.filterMap(Record.keys(grouped), (root) => (inside(root)(file) ? Result.failVoid : Result.succeed([root, root] as const))));
    const suites = Record.collect(grouped, (root, group) => {
        const own = loaded.filter((at) => (findProjectForPath(at, roots) ?? root) === root);
        const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
        const homes = group.map(Struct.get('home')).filter((home) => home !== root && isWorkspacePath(home));
        const written = Array.dedupe([...Array.fromNullishOr(outputPath), ...[...group.flatMap(Struct.get('written')), ...shared].map(relativize)]).filter(inside('.'));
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
