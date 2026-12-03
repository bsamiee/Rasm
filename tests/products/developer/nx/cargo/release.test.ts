import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Cargo, execute } from '@rasm/nx-cargo/executors/cargo';
import { execute as publish, Publish } from '@rasm/nx-cargo/executors/release-publish';
import { outputs, shimmed, taskGraph, targetOptions, it as workspaced } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { cargo, toolchain } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
    ...toolchain,
    'rust/Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'rust/crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\ndescription = "Doubles"\nlicense = "MIT"\nrepository = "https://example.com/fixture"\n',
    'rust/crates/kit/src/lib.rs': 'pub fn double(value: u32) -> u32 {\n    value * 2\n}\n',
    'rust/crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.2.0"\nedition = "2024"\ndescription = "Prints"\nlicense = "MIT"\nrepository = "https://example.com/fixture"\n\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n',
    'rust/crates/app/src/main.rs': 'fn main() {\n    println!("{}", kit::double(1));\n}\n',
};
const sealed = {
    ...crates,
    'rust/crates/sealed/Cargo.toml': '[package]\nname = "nx-fixture-sealed"\nversion = "0.1.0"\nedition = "2024"\npublish = false\n',
    'rust/crates/sealed/src/lib.rs': 'pub fn three() -> u32 {\n    3\n}\n',
    'rust/crates/adder/Cargo.toml': '[package]\nname = "nx-fixture-adder"\nversion = "0.1.0"\nedition = "2024"\ndescription = "Adds"\nlicense = "MIT"\nrepository = "https://example.com/fixture"\n\n[dependencies]\nnx-fixture-sealed = { path = "../sealed", version = "0.1.0" }\n',
    'rust/crates/adder/src/main.rs': 'fn main() {\n    println!("{}", nx_fixture_sealed::three());\n}\n',
};

const CLOSURES = [
    ['app', ['--package', 'app', '--package', 'kit']],
    ['kit', ['--package', 'kit']],
    ['nx_fixture_adder', ['--package', 'nx-fixture-adder', '--package', 'nx-fixture-sealed']],
    ['nx_fixture_sealed', ['--package', 'nx-fixture-sealed']],
] as const;
const INDEPENDENT = { projects: ['*'], projectsRelationship: 'independent' };
const PUBLISHED = 'publish --package path+file://<root>/rust/crates/app#app --locked';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend('tagged', ({ workspace }) => async (release: object, tags: readonly string[], status: number, written: Readonly<Record<string, string>> = {}) => {
    workspace.write({ ...crates, ...written, '.gitignore': '.bin\n*.txt\n', 'nx.json': JSON.stringify({ release }) }).committed(...tags);
    const graph = await workspace.graph(cargo);
    shimmed(join(workspace.root, '.bin'), { cargo: String.raw`printf '%s\n' "$*" >> "$(dirname "$0")/../cargo.txt"` });
    vi.stubGlobal('fetch', (url: string | URL) => Promise.resolve(String(url) === 'https://index.crates.io/3/a/app' ? new Response('{"name":"app","vers":"0.2.0","yanked":false,"pubtime":"2026-01-01T00:00:00Z"}\n', { status }) : new Response(null, { status: 404 })));
    vi.stubEnv('CARGO_REGISTRY_TOKEN', 'token');
    await publish(await targetOptions(Publish, graph, 'app', 'nx-release-publish'), workspace.context(graph, 'app', 'nx-release-publish'));
    return existsSync(join(workspace.root, 'cargo.txt')) ? readFileSync(join(workspace.root, 'cargo.txt'), 'utf-8').replaceAll(workspace.root, '<root>').trim().split('\n') : [];
});

describe('pack--cargo', () => {
    it('packs a crate depending on another workspace crate into the archive its outputs name, holding its manifest and sources', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile'], { cwd: join(workspace.root, 'rust') }));

        const { success } = await execute(await targetOptions(Cargo, graph, 'app', 'pack--cargo'), workspace.context(graph, 'app', 'pack--cargo'));

        const [archive = ''] = outputs(graph, 'app', 'pack--cargo');
        expect(success).toBe(true);
        expect(
            execFileSync(...workspace.spawned('tar', ['-tzf', join(workspace.root, archive)], { encoding: 'utf-8' }))
                .split('\n')
                .filter((entry) => ['app-0.2.0/Cargo.toml', 'app-0.2.0/src/main.rs', 'app-0.2.0/Cargo.lock'].includes(entry))
                .toSorted(),
        ).toStrictEqual(['app-0.2.0/Cargo.lock', 'app-0.2.0/Cargo.toml', 'app-0.2.0/src/main.rs']);
    });

    it('infers a pack for exactly the versioned crates cargo package accepts, none for a crate whose path dependency publishes nowhere', async ({ workspace }) => {
        const graph = await workspace.write(sealed).graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile'], { cwd: join(workspace.root, 'rust') }));

        const accepted = CLOSURES.filter(([, selected]) => spawnSync(...workspace.spawned('cargo', ['package', ...selected, '--no-verify', '--locked'], { cwd: join(workspace.root, 'rust') })).status === 0).map(([project]) => project);
        expect(
            Object.keys(graph.nodes)
                .filter((project) => 'pack--cargo' in (graph.nodes[project]?.data.targets ?? {}))
                .toSorted(),
        ).toStrictEqual(accepted);
        expect(accepted).toStrictEqual(['app', 'kit', 'nx_fixture_sealed']);
    });
});

describe('nx-release-publish', () => {
    it('publishes a crate after each workspace crate it depends on, running nothing else first', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(cargo);

        const { tasks } = taskGraph(graph, ['app'], ['nx-release-publish']);

        expect(Object.keys(tasks).toSorted()).toStrictEqual(['app:nx-release-publish', 'kit:nx-release-publish']);
    });

    it.for([
        { case: 'its own tag and the registry lacks its version', release: INDEPENDENT, tags: ['kit@0.1.0', 'app@0.2.0'], status: 404, ran: [PUBLISHED] },
        { case: 'its own tag and the registry holds its version', release: INDEPENDENT, tags: ['app@0.2.0'], status: 200, ran: [] },
        { case: 'its own tag and the index answering 410 Gone for the crate', release: INDEPENDENT, tags: ['app@0.2.0'], status: 410, ran: [PUBLISHED] },
        { case: 'its own tag and the index answering 451 Unavailable For Legal Reasons for the crate', release: INDEPENDENT, tags: ['app@0.2.0'], status: 451, ran: [PUBLISHED] },
        { case: 'only the tag of another project', release: INDEPENDENT, tags: ['kit@0.1.0'], status: 404, ran: [] },
        { case: 'the tag a group pattern naming its group makes', release: { groups: { crates: { ...INDEPENDENT, releaseTag: { pattern: '{releaseGroupName}/{projectName}@{version}' } } } }, tags: ['crates/app@0.2.0'], status: 404, ran: [PUBLISHED] },
        { case: 'a prerelease alone under a release tag stating strictPreid false', release: { ...INDEPENDENT, releaseTag: { strictPreid: false } }, tags: ['app@0.3.0-beta.1'], status: 404, ran: [PUBLISHED] },
        { case: 'a prerelease alone under the strict preid Nx defaults to, which reads stable tags alone', release: INDEPENDENT, tags: ['app@0.3.0-beta.1'], status: 404, ran: [] },
    ])('runs cargo with $ran where HEAD holds $case', async ({ release, tags, status, ran }, { tagged }) => {
        await expect(tagged(release, tags, status)).resolves.toStrictEqual(ran);
    });

    it('publishes a crate naming crates-io alone in its publish list under the CARGO_REGISTRY_TOKEN Cargo reads for crates.io', async ({ tagged }) => {
        const named = '[package]\nname = "app"\nversion = "0.2.0"\nedition = "2024"\ndescription = "Prints"\nlicense = "MIT"\nrepository = "https://example.com/fixture"\npublish = ["crates-io"]\n\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n';

        const ran = await tagged(INDEPENDENT, ['app@0.2.0'], 404, { 'rust/crates/app/Cargo.toml': named });

        expect(ran).toStrictEqual([PUBLISHED]);
    });
});
