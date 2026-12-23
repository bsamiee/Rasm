import { dirname, relative } from 'node:path';
import rust from '@rasm/nx-rust';
import { matchError } from '@rasm/testing-nx/match-error';
import { Record, Schema, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/cargo-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMetadata = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ packages: Schema.Array(Schema.Struct({ manifest_path: Schema.String })) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const PACKAGES = { 'core-kit': { files: { 'src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n' } }, cli: { manifest: '\n[dependencies]\ncore-kit = { path = "../core-kit", version = "0.1.0" }\n', files: { 'src/main.rs': 'fn main() {\n    println!("{}", core_kit::one());\n}\n' } } };

// --- [TESTS] ---------------------------------------------------------------------------

describe('projects', () => {
    test('infers one project at the folder of each package cargo metadata lists, running no cargo itself', async ({ workspace, crates, cargo }) => {
        crates({ ...PACKAGES, excluded: { files: { 'src/lib.rs': '' } } }).write({ 'Cargo.toml': '[package]\nname = "root-app"\nversion = "0.1.0"\nedition = "2024"\n\n[workspace]\nresolver = "3"\nmembers = ["crates/*"]\nexclude = ["crates/excluded"]\n', 'src/main.rs': 'fn main() {}\n' });
        const listed = decodeMetadata(cargo('metadata', '--no-deps', '--format-version', '1').stdout).packages.map(({ manifest_path }) => relative(workspace.root, dirname(manifest_path)) || '.');

        const graph = await workspace.commands({}, { path: '' }).graph(rust);

        expect(listed.toSorted()).toStrictEqual(['.', 'crates/cli', 'crates/core-kit']);
        expect(new Set(Record.values(graph.nodes).map(({ data }) => data.root))).toStrictEqual(new Set([...listed, 'crates/excluded']));
    });

    test('refuses a member manifest it cannot parse, naming its file and line', async ({ crates }) => {
        const pending = crates(PACKAGES).write({ 'crates/broken/Cargo.toml': '[package\nname = ' }).graph(rust);

        await expect(pending).rejects.toSatisfy((error) => [/crates\/broken\/Cargo\.toml/v, /line 1/v].every((pattern) => matchError(pattern)(error)));
    });
});

describe('dependencies', () => {
    test('moves an inherited dependency to the crate the workspace manifest renames it to, no member manifest changing', async ({ workspace, crates }) => {
        const inheriting = (selected: string) => `[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[workspace.dependencies]\nselection = { package = "${selected}", path = "crates/${selected}" }\n`;
        crates({ 'core-kit': PACKAGES['core-kit'], replacement: PACKAGES['core-kit'], cli: { manifest: '\n[dependencies]\nselection.workspace = true\n', files: { 'src/main.rs': 'fn main() {\n    selection::one();\n}\n' } } });
        const before = await workspace.write({ 'Cargo.toml': inheriting('core-kit') }).graph(rust);

        const after = await workspace.write({ 'Cargo.toml': inheriting('replacement') }).graph(rust, undefined, before);

        expect([before, after].map(({ dependencies }) => dependencies['cli']?.map(Struct.get('target')))).toStrictEqual([['core_kit'], ['replacement']]);
    });

    test.for([
        { case: 'another plugin infers', files: { 'app/project.json': '{ "name": "App.Host" }' }, targets: ['App.Host', 'core_kit'] },
        { case: 'no plugin infers', files: {}, targets: ['core_kit'] },
    ])('links a crate to an implicit dependency no package can be named after where $case it', async ({ files, targets }, { crates }) => {
        const graph = await crates({ ...PACKAGES, cli: { ...PACKAGES.cli, manifest: `${PACKAGES.cli.manifest}\n[package.metadata.nx]\nimplicitDependencies = ["App.Host"]\n` } })
            .write(files)
            .graph(rust);

        expect(graph.dependencies['cli']?.map(Struct.get('target')).toSorted()).toStrictEqual(targets);
    });

    test('refuses an implicit dependency a package could be named after and no project carries', async ({ crates }) => {
        const pending = crates({ cli: { manifest: '\n[package.metadata.nx]\nimplicitDependencies = ["core_kti"]\n', files: PACKAGES.cli.files } }).graph(rust);

        await expect(pending).rejects.toSatisfy(matchError(/core_kti/v));
    });
});
