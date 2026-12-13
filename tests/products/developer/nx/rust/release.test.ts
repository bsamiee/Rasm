import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import rust from '@rasm/nx-rust';
import { runCargo } from '@rasm/nx-rust/executors/cargo/executor';
import { releasePublish } from '@rasm/nx/executors/release-publish/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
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
const PUBLISHED = 'publish --package app --locked';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('tagged', ({ workspace }) =>
    async (tags: readonly string[], status: number, written: Readonly<Record<string, string>> = {}) => {
        workspace
            .install(import.meta.resolve('nx/package.json'))
            .write({ ...crates, ...written, '.gitignore': '.bin\n*.txt\nnode_modules\n', 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }' })
            .committed(...tags);
        const graph = await workspace.graph(rust);
        Workspace.prependPath(join(workspace.root, '.bin'), { cargo: String.raw`printf '%s\n' "$*" >> "$(dirname "$0")/../cargo.txt"` });
        vi.spyOn(globalThis, 'fetch').mockImplementation((input, init) => Promise.resolve(new Request(input, init).url === 'https://index.crates.io/3/a/app' ? new Response('{"name":"app","vers":"0.2.0","yanked":false}\n', { status }) : new Response(null, { status: 404 })));
        vi.stubEnv('CARGO_REGISTRY_TOKEN', 'token');
        await workspace.execute(releasePublish, { graph, project: 'app', target: 'nx-release-publish' });
        return existsSync(join(workspace.root, 'cargo.txt')) ? readFileSync(join(workspace.root, 'cargo.txt'), 'utf-8').trim().split('\n') : [];
    });

describe('pack', () => {
    it('packs a crate depending on another workspace crate into the archive its outputs name, holding its manifest and sources, and infers attach', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile'], { cwd: join(workspace.root, 'rust') }));

        const { success } = await workspace.execute(runCargo, { graph, project: 'app', target: 'pack' });

        const [archive = ''] = Workspace.outputs({ graph, project: 'app', target: 'pack' });

        expect(success).toBe(true);
        expect(graph.nodes['app']?.data.targets?.['attach']).toMatchObject({ executor: '@rasm/nx:attach', dependsOn: ['pack'] });
        expect(
            execFileSync(...workspace.spawned('tar', ['-tzf', join(workspace.root, archive)], { encoding: 'utf-8' }))
                .split('\n')
                .filter((entry) => ['app-0.2.0/Cargo.toml', 'app-0.2.0/src/main.rs', 'app-0.2.0/Cargo.lock'].includes(entry))
                .toSorted(),
        ).toStrictEqual(['app-0.2.0/Cargo.lock', 'app-0.2.0/Cargo.toml', 'app-0.2.0/src/main.rs']);
    });

    it('infers a pack for exactly the versioned crates cargo package accepts, none for a crate whose path dependency publishes nowhere', async ({ workspace }) => {
        const graph = await workspace.write(sealed).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile'], { cwd: join(workspace.root, 'rust') }));

        const accepted = CLOSURES.filter(([, selected]) => spawnSync(...workspace.spawned('cargo', ['package', ...selected, '--no-verify', '--locked'], { cwd: join(workspace.root, 'rust') })).status === 0).map(([project]) => project);

        expect(
            Record.keys(graph.nodes)
                .filter((project) => 'pack' in (graph.nodes[project]?.data.targets ?? {}))
                .toSorted(),
        ).toStrictEqual(accepted);
        expect(accepted).toStrictEqual(['app', 'kit', 'nx_fixture_sealed']);
    });

    it('infers archives only where Cargo can normalize Git dependencies', async ({ workspace }) => {
        const git = 'git = "https://example.invalid/dependency"';
        const cases = [
            { name: 'normal', dependency: `[dependencies]\nsource = { ${git} }\n`, packages: false },
            { name: 'inherited', dependency: "[target.'cfg(any( unix, windows ))'.build-dependencies]\nsource.workspace = true\n", packages: false },
            { name: 'development', dependency: '[dev-dependencies]\nsource.workspace = true\n', packages: true },
            { name: 'versioned', dependency: `[dependencies]\nsource = { ${git}, version = "1" }\n`, packages: true },
            { name: 'wildcard', dependency: `[dependencies]\nsource = { ${git}, version = "*" }\n`, packages: true },
        ];
        const graph = await workspace
            .write({
                'rust/Cargo.toml': `${crates['rust/Cargo.toml']}\n[workspace.dependencies]\nsource = { ${git}, package = "upstream" }\n`,
                ...Record.fromEntries(
                    cases.flatMap(
                        ({ name, dependency }) =>
                            [
                                [`rust/crates/${name}/Cargo.toml`, `[package]\nname = "${name}"\nversion = "0.1.0"\nedition = "2024"\n\n${dependency}`],
                                [`rust/crates/${name}/src/lib.rs`, ''],
                            ] as const,
                    ),
                ),
            })
            .graph(rust);

        expect(
            cases.map(({ name }) => {
                const { status, stderr } = spawnSync(...workspace.spawned('cargo', ['package', '-p', name, '--allow-dirty', '--exclude-lockfile', '--no-verify', '--offline'], { cwd: join(workspace.root, 'rust'), encoding: 'utf-8' }));
                const { pack, attach, 'nx-release-publish': publish } = graph.nodes[name]?.data.targets ?? {};
                return [name, status === 0, stderr.includes('does not specify a version'), Boolean(pack), Boolean(attach), Boolean(publish), Boolean(graph.nodes[name]?.data.release)];
            }),
        ).toStrictEqual(cases.map(({ name, packages }) => [name, packages, !packages, packages, packages, packages, true]));
    });
});

describe('nx-release-publish', () => {
    it.for([
        { case: 'its own tag and the registry lacks its version', tags: ['kit@0.1.0', 'app@0.2.0'], status: 404, ran: [PUBLISHED] },
        { case: 'its own tag and the registry holds its version', tags: ['app@0.2.0'], status: 200, ran: [] },
    ])('runs cargo with $ran where HEAD holds $case', async ({ tags, status, ran }, { tagged }) => {
        await expect(tagged(tags, status)).resolves.toStrictEqual(ran);
    });

    it('publishes crate naming crates-io only in publish list under CARGO_REGISTRY_TOKEN Cargo reads for crates.io', async ({ tagged }) => {
        const named = '[package]\nname = "app"\nversion = "0.2.0"\nedition = "2024"\ndescription = "Prints"\nlicense = "MIT"\nrepository = "https://example.com/fixture"\npublish = ["crates-io"]\n\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n';

        const ran = await tagged(['app@0.2.0'], 404, { 'rust/crates/app/Cargo.toml': named });

        expect(ran).toStrictEqual([PUBLISHED]);
    });

    it('preserves the final path segment of a custom sparse registry index URL lacking a trailing slash', async ({ workspace }) => {
        const custom = '[package]\nname = "app"\nversion = "0.2.0"\nedition = "2024"\ndescription = "Prints"\nlicense = "MIT"\nrepository = "https://example.com/fixture"\npublish = ["private"]\n\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n';
        workspace
            .install(import.meta.resolve('nx/package.json'))
            .write({
                ...crates,
                '.gitignore': '.bin\n*.txt\nnode_modules\n',
                'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
                'rust/.cargo/config.toml': '[registries.private]\nindex = "sparse+https://registry.example.com/api/index"\n',
                'rust/crates/app/Cargo.toml': custom,
            })
            .committed('app@0.2.0');
        const graph = await workspace.graph(rust);
        const receiver = vi.spyOn(globalThis, 'fetch').mockRejectedValue(new Error('unexpected registry request')).mockResolvedValueOnce(new Response('{"name":"app","vers":"0.2.0","yanked":false}\n'));
        vi.stubEnv('CARGO_REGISTRIES_PRIVATE_TOKEN', 'token');

        await workspace.execute(releasePublish, { graph, project: 'app', target: 'nx-release-publish' });

        expect(receiver.mock.calls.map(([input, init]) => new Request(input, init).url)).toStrictEqual(['https://registry.example.com/api/index/3/a/app']);
    });
});
