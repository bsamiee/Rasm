import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-workspace';
import { clean } from '@rasm/nx/executors/clean/executor';
import { upgrade } from '@rasm/nx/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const manifest = { 'package.json': '{ "name": "repo", "private": true }' };
const checkout = (version: number) => `uses: actions/checkout@v${version}\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('inferred', ({ workspace }) => {
        workspace.install(import.meta.resolve('@rasm/nx/package.json')).write({ 'nx.json': '{}' });
        const graph = (files: Parameters<typeof workspace.write>[0]) => workspace.write(files).graph(plugin);
        return { graph, read: (file: string) => readFileSync(join(workspace.root, file), 'utf-8'), upgrade: async (files: Parameters<typeof graph>[0], dryRun = false) => workspace.execute(upgrade, { graph: await graph(files), project: 'repo', target: 'upgrade' }, { dryRun }) };
    });

describe('clean target', () => {
    test.for([
        { manifests: manifest, configuration: undefined, kept: ['cache/entry.bin'] },
        { manifests: manifest, configuration: 'cache', kept: [] },
        { manifests: { 'project.json': '{ "name": "repo" }' }, configuration: 'cache', kept: [] },
        { manifests: { ...manifest, 'project.json': '{ "name": "repo" }' }, configuration: 'cache', kept: [] },
    ])('empties the artifacts folder, and the cache folder under the $configuration configuration, of a root holding $manifests', async ({ manifests, configuration, kept }, { workspace, inferred }) => {
        vi.stubEnv('ARTIFACTS_DIR', join(workspace.root, 'artifacts'));
        vi.stubEnv('CACHE_DIR', join(workspace.root, 'cache'));
        const graph = await inferred.graph({ ...manifests, 'artifacts/app.zip': '', 'cache/entry.bin': '' });

        await workspace.execute(clean, { graph, project: 'repo', target: 'clean', configuration });

        expect([...workspace.files('node_modules', '.cache', 'nx.json', ...Object.keys(manifests))]).toStrictEqual(kept);
    });
});

describe('upgrade target', () => {
    test.for(['.github/workflows/ci.yml', 'support/bootstrap/action.yaml'])('appears once %s exists and moves the actions it uses', async (file, { workspace, inferred }) => {
        const before = await inferred.graph(manifest);
        workspace.commands({ jactionlint: `printf '%s' '${checkout(5)}' > '${file}'` });
        await inferred.upgrade({ [file]: checkout(4) });

        expect([before.nodes['repo']?.data.targets?.['upgrade'], inferred.read(file)]).toStrictEqual([undefined, checkout(5)]);
    });

    test('writes no workflow in a dry run', async ({ workspace, inferred }) => {
        workspace.commands({ jactionlint: `printf '%s' '${checkout(5)}' > .github/workflows/ci.yml` });
        await inferred.upgrade({ ...manifest, '.github/workflows/ci.yml': checkout(4) }, true);

        expect(inferred.read('.github/workflows/ci.yml')).toBe(checkout(4));
    });

    test('writes the Actions lock afresh from the moved workflows', async ({ workspace, inferred }) => {
        workspace.commands({ jactionlint: `[ ! -e .github/workflows/actions.lock ] && printf '%s' '${checkout(5)}' > .github/workflows/ci.yml`, 'gh-actions-lock': 'cat .github/workflows/ci.yml > .github/workflows/actions.lock' });
        await inferred.upgrade({ ...manifest, '.github/workflows/ci.yml': checkout(4), '.github/workflows/actions.lock': 'stale\n' });

        expect([inferred.read('.github/workflows/ci.yml'), inferred.read('.github/workflows/actions.lock')]).toStrictEqual([checkout(5), checkout(5)]);
    });

    test('pins the actions of each GitHub flake input to its locked revision and leaves other actions alone', async ({ workspace, inferred }) => {
        const lock = { version: 7, root: 'root', nodes: { root: { inputs: { forge: 'forge', local: 'local' } }, forge: { locked: { type: 'github', owner: 'acme', repo: 'forge.nix', rev: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' } }, local: { locked: { type: 'path', path: '/opt/local' } } } };
        const uses = (revision: string) => `uses: acme/forge.nix/setup@${revision}\nuses: acme/forge@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\nuses: other/tool@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n`;
        workspace.commands({ jactionlint: 'true' });
        await inferred.upgrade({ ...manifest, 'flake.lock': Formatter.formatJson(lock), '.github/workflows/ci.yml': uses('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa') });

        expect(inferred.read('.github/workflows/ci.yml')).toBe(uses('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'));
    });

    test.for([
        { dryRun: false, pinned: '1.2.0' },
        { dryRun: true, pinned: '1.0.0' },
    ])('pins the hk packages of the hooks to the hk release of the flake ($pinned) where dryRun is $dryRun', async ({ dryRun, pinned }, { workspace, inferred }) => {
        const hooks = (version: string) => `amends "https://github.com/jdx/hk/releases/download/v${version}/hk@${version}#/Config.pkl"\nimport "https://github.com/jdx/hk/releases/download/v${version}/hk@${version}#/Builtins.pkl"\n`;
        workspace.commands({ nix: 'case "$1" in flake) printf "{}" > "$4" ;; eval) printf 1.2.0 ;; esac' });
        await inferred.upgrade({ ...manifest, 'flake.nix': '{ outputs = _: { }; }\n', '.config/hk.pkl': hooks('1.0.0') }, dryRun);

        expect(inferred.read('.config/hk.pkl')).toBe(hooks(pinned));
    });
});
