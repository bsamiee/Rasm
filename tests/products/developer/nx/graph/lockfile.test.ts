import { Workspace } from '@rasm/testing-nx/workspace';
import { getLockFileNodesForName } from 'nx/src/plugins/js/lock-file/lock-file';
import { lockFileDependencyChanges } from 'nx/src/plugins/js/project-graph/affected/lock-file-changes';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const ALL = { externals: [], changedExternalTypes: ['npm'], projects: [] };
const FILE = 'pnpm-lock.yaml';
const MANIFEST = { name: 'repo', version: '1.0.0' };
const NX_JSON = { pluginsConfig: { '@nx/js': { projectsAffectedByDependencyUpdates: 'auto' as const } } };

const direct = (name: string, version: string) => `      ${name}:\n        specifier: '*'\n        version: ${version}\n`;

const lockFile = ({ app = [direct('tool', '1.0.0'), direct('ui', '1.0.0(peer@1.0.0)')], helper = '1.0.0', extra = '1.0.0', removedPackages = [] }: { readonly app?: readonly string[]; readonly helper?: string; readonly extra?: string; readonly removedPackages?: readonly string[] } = {}) =>
    [
        "lockfileVersion: '9.0'\n",
        `importers:\n\n  .:\n    dependencies:\n${direct('tool', '1.0.0')}${direct('extra', extra)}\n  libs/app:\n    dependencies:\n${app.join('')}\n  libs/web:\n    dependencies:\n${['1.0.0', '2.0.0'].map((version) => direct(`tool-${version[0]}`, `tool@${version}`)).join('')}${direct('consumer', '1.0.0')}${direct('ui', '1.0.0(peer@2.0.0)')}`,
        `packages:\n\n${['consumer@1.0.0', `extra@${extra}`, 'helper@1.0.0', 'helper@2.0.0', 'peer@1.0.0', 'peer@2.0.0', 'tool@1.0.0', 'tool@2.0.0', 'ui@1.0.0', ...removedPackages.map((name) => `${name}@1.0.0`)].map((key) => `  ${key}:\n    resolution: {integrity: sha512-${key}}\n`).join('\n')}`,
        `snapshots:\n\n  consumer@1.0.0:\n    dependencies:\n      helper: ${helper}\n${removedPackages.map((name) => `      ${name}: 1.0.0\n`).join('')}\n${[`extra@${extra}`, 'helper@1.0.0', 'helper@2.0.0', 'peer@1.0.0', 'peer@2.0.0', 'tool@1.0.0', 'tool@2.0.0', ...removedPackages.map((name) => `${name}@1.0.0`)].map((key) => `  ${key}: {}\n`).join('\n')}\n${['1.0.0', '2.0.0'].map((version) => `  ui@1.0.0(peer@${version}):\n    dependencies:\n      peer: ${version}\n`).join('\n')}`,
    ].join('\n');

const select = (workspace: Workspace, head: string, read = (_: string, revision: string | void) => (revision === 'base' ? lockFile() : head)) => {
    workspace.write({ [FILE]: head, 'node_modules/.modules.yaml': '' });
    const externalNodes = getLockFileNodesForName(FILE, head, head, MANIFEST).nodes;
    return lockFileDependencyChanges(calculateFileChanges([FILE], { base: 'base', head: 'head' }, read), {}, NX_JSON, MANIFEST, { nodes: {}, dependencies: {}, externalNodes });
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('lock file selection', () => {
    it.for<readonly [string, Parameters<typeof lockFile>[0], readonly string[]]>([
        ['nothing when every reader resolves as before', {}, []],
        ['a package released in another version', { extra: '1.1.0' }, ['npm:extra']],
        ['a package redirected to a version already installed', { app: [direct('tool', '2.0.0'), direct('ui', '1.0.0(peer@1.0.0)')] }, ['npm:tool', 'npm:tool@2.0.0']],
        ['a package redirected to another peer variant', { app: [direct('tool', '1.0.0'), direct('ui', '1.0.0(peer@2.0.0)')] }, ['npm:ui']],
        ['a package reading another installed version of its dependency', { helper: '2.0.0' }, ['npm:consumer']],
        ['nothing for a package one project drops', { app: [direct('tool', '1.0.0')] }, []],
        ['nothing for an installed package another project adds', { app: [direct('tool', '1.0.0'), direct('ui', '1.0.0(peer@1.0.0)'), direct('peer', '1.0.0')] }, []],
    ])('names %s', ([, head, externals], { workspace }) => {
        const selected = select(workspace, lockFile(head));

        expect({ ...selected, externals: selected.externals.toSorted() }).toStrictEqual({ externals, changedExternalTypes: [], projects: [] });
    });

    it('names the readers of a package that leaves the lock file, and every npm reader once a revision is unreadable', ({ workspace }) => {
        const head = lockFile();
        const removed = select(workspace, head, (_, revision) => (revision === 'base' ? lockFile({ removedPackages: ['gone'] }) : head));
        const unreadable = select(workspace, head, () => {
            throw new Error('unknown revision');
        });

        expect({ removed, unreadable }).toStrictEqual({ removed: { ...ALL, externals: ['npm:consumer'], changedExternalTypes: [] }, unreadable: ALL });
    });
});
