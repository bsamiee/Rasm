import assert from 'node:assert/strict';
import { once } from 'node:events';
import { existsSync, readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { stripVTControlCharacters } from 'node:util';
import { releasePublishExecutor } from '@rasm/nx/executors/release-publish/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const hostile = ".artifacts/lib/lib-'{args.file}-{args}-$(touch PWNED).tgz";
const independent = { projects: ['*'], projectsRelationship: 'independent' };
const pushed = String.raw`printf '%s|%s|%s|%s\n' {args.file} {args.version} {args.tag} {args.distTag} >> published.txt`;
const target = { pack: { executor: 'nx:noop', outputs: ['{workspaceRoot}/.artifacts/lib'] }, 'nx-release-publish': { executor: 'nx:noop', dependsOn: ['pack'], inputs: [{ dependentTasksOutputFiles: '**/*.tgz' }] } };

const test = Workspace.it.extend(
    'publish',
    ({ workspace }) =>
        async ({
            files = { '.artifacts/lib/lib-1.0.0.tgz': 'archive' },
            project = {},
            tags = ['lib@1.0.0'],
            release = independent,
            options,
        }: {
            readonly files?: Readonly<Record<string, string>> | undefined;
            readonly project?: object | undefined;
            readonly tags?: readonly string[] | undefined;
            readonly release?: object | undefined;
            readonly options: object;
        }) => {
            vi.stubEnv('PUBLISH_TOKEN', 'token-value');
            vi.stubEnv('BLANK_TOKEN', '');
            workspace.write({ '.gitignore': '.artifacts\n*.txt\nnode_modules\n', 'nx.json': Formatter.formatJson({ release }), 'lib/project.json': Formatter.formatJson({ name: 'lib', ...project, targets: target }), ...files }).committed(...tags);
            const graph = await workspace.graph({});

            const failure = await workspace
                .execute(releasePublishExecutor, { graph, project: 'lib', target: 'nx-release-publish' }, { credentials: ['PUBLISH_TOKEN'], ...options })
                .then(() => undefined)
                .catch((error: unknown) => error);

            const record = join(workspace.root, 'published.txt');
            return {
                failure,
                published: existsSync(record) ? readFileSync(record, 'utf-8').trim().split('\n') : [],
                touched: existsSync(join(workspace.root, 'PWNED')),
                printed: stripVTControlCharacters(workspace.printed)
                    .split(/\r?\n/v)
                    .filter((line) => line.length > 0 && !line.startsWith('> ')),
            };
        },
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('release-publish executor', () => {
    test.for([
        { case: 'HEAD holds a release tag', input: { options: { commands: [pushed] } }, published: ['.artifacts/lib/lib-1.0.0.tgz|1.0.0|lib@1.0.0|latest'], printed: [] },
        { case: 'its commands state a folder and variables', input: { options: { commands: [String.raw`printf '%s\n' "$CHANNEL" >> ../published.txt`], cwd: 'lib', env: { CHANNEL: 'stable' } } }, published: ['stable'], printed: [] },
        { case: 'HEAD holds no tag of the project', input: { tags: ['other@1.0.0'], options: { commands: [pushed] } }, published: [], printed: ['skipped lib: no tag at HEAD'] },
        {
            case: 'a dry run lacks a tag and credentials',
            input: { tags: [], options: { commands: [pushed], preview: [String.raw`printf '%s|%s\n' preview {args.file} >> published.txt`], credentials: ['UNSET_TOKEN'], dryRun: true } },
            published: ['preview|.artifacts/lib/lib-1.0.0.tgz'],
            printed: ['dry-run lib: UNSET_TOKEN not set', String.raw`would run: printf '%s|%s|%s|%s\n' .artifacts/lib/lib-1.0.0.tgz '<version>' '<tag>' latest >> published.txt`],
        },
        { case: 'a prerelease tag', input: { tags: ['lib@1.0.0-beta.2'], release: { ...independent, releaseTag: { strictPreid: false } }, options: { commands: [pushed] } }, published: ['.artifacts/lib/lib-1.0.0.tgz|1.0.0-beta.2|lib@1.0.0-beta.2|beta'], printed: [] },
        { case: 'a file name contains shell syntax and Nx placeholders', input: { files: { [hostile]: 'archive' }, options: { commands: [String.raw`printf '%s\n' {args.file} >> published.txt`] } }, published: [hostile], printed: [] },
        {
            case: 'an argument list mixes file and version tokens with empty and forwarded arguments',
            input: {
                files: { [hostile]: 'archive', 'write.mjs': "import { appendFileSync } from 'node:fs';\n\nappendFileSync('published.txt', process.argv.slice(2).join('|'));\n" },
                options: { commands: [[execPath, 'write.mjs', '--file={args.file}', '', '{args.version}:{args.tag}']], __unparsed__: ['--', 'two words', '', '--verbose', '$(touch PWNED)', '--'] },
            },
            published: [`--file=${hostile}||1.0.0:lib@1.0.0|--|two words||--verbose|$(touch PWNED)|--`],
            printed: [],
        },
    ])('publishes $published where $case', async ({ input, published, printed }, { publish }) => {
        await expect(publish(input)).resolves.toStrictEqual({ failure: undefined, published, touched: false, printed });
    });

    test('fails a tagged release whose credentials are unset or empty, naming each', async ({ publish }) => {
        const outcome = await publish({ options: { commands: [pushed], credentials: ['PUBLISH_TOKEN', 'UNSET_TOKEN', 'BLANK_TOKEN'] } });

        expect([outcome.published, matchError(/lib: refused \(UNSET_TOKEN, BLANK_TOKEN not set\)/v)(outcome.failure)]).toStrictEqual([[], true]);
    });

    test('gives its commands a scratch folder that is gone once they finish', async ({ publish }) => {
        const {
            failure,
            published: [scratch = ''],
        } = await publish({ options: { commands: [String.raw`touch {args.scratch}/made && printf '%s\n' {args.scratch} >> published.txt`] } });

        expect([failure, scratch.length > 0, existsSync(scratch)]).toStrictEqual([undefined, true, false]);
    });

    test.for([
        { registryFiles: ['lib-1.0.0-mac.tgz'], published: ['.artifacts/lib/lib-1.0.0-win.tgz|1.0.0|lib@1.0.0|latest'], printed: ['skipped .artifacts/lib/lib-1.0.0-mac.tgz: registry already holds 1.0.0 (listing)'] },
        {
            registryFiles: ['lib-1.0.0-mac.tgz', 'lib-1.0.0-win.tgz'],
            published: [],
            printed: ['skipped .artifacts/lib/lib-1.0.0-mac.tgz: registry already holds 1.0.0 (listing)', 'skipped .artifacts/lib/lib-1.0.0-win.tgz: registry already holds 1.0.0 (listing)', 'skipped lib: all release files already published at 1.0.0'],
        },
    ])('publishes $published where the registry of the version actions holds $registryFiles', async ({ registryFiles, published, printed }, { workspace, publish }) => {
        workspace.install(import.meta.resolve('nx/package.json'));

        const outcome = await publish({
            files: {
                '.artifacts/lib/lib-1.0.0-mac.tgz': 'mac',
                '.artifacts/lib/lib-1.0.0-win.tgz': 'win',
                'listing.mjs': `import { VersionActions } from 'nx/release';\n\nexport default class extends VersionActions {\n    validManifestFilenames = ['project.json'];\n    async readCurrentVersionFromRegistry(_tree, { file }) {\n        return { currentVersion: ${Formatter.formatJson(registryFiles)}.some((name) => file.endsWith(name)) ? '1.0.0' : null, logText: 'listing' };\n    }\n}\n`,
            },
            project: { release: { version: { versionActions: './listing.mjs' } } },
            options: { commands: [pushed] },
        });

        expect(outcome).toStrictEqual({ failure: undefined, published, touched: false, printed });
    });

    test.for([
        { version: '0.9.0', status: 200, published: ['.artifacts/lib/lib-1.0.0.tgz|0.9.0|lib@0.9.0|latest'], isRefused: false },
        { version: '1.0.0', status: 200, published: [], isRefused: false },
        { version: '2.0.0-beta.1', status: 200, published: [], isRefused: false },
        { version: '1.0.0', status: 403, published: [], isRefused: true },
    ])('publishes $published for $version where npm answers $status', async ({ version, status, published, isRefused }, { workspace, publish }) => {
        const manifest = { name: '@scope/lib', version };
        const versions = Record.fromIterableWith(['1.0.0', '2.0.0', '2.0.0-beta.1', '2.0.0-beta.2'], (registryVersion) => [registryVersion, { ...manifest, version: registryVersion }]);
        await using registry = createServer((_request, response) => {
            response.writeHead(status, { 'content-type': 'application/json' });
            response.end(Formatter.formatJson(status === 200 ? { _id: manifest.name, name: manifest.name, versions, 'dist-tags': { latest: '2.0.0', beta: '2.0.0-beta.2' } } : { error: 'Forbidden' }));
        }).listen(0, '127.0.0.1');
        await once(registry, 'listening');
        const address = registry.address();
        assert.ok(address !== null && typeof address !== 'string');
        workspace.install(import.meta.resolve('nx/package.json'), import.meta.resolve('@nx/js/package.json'));

        const outcome = await publish({
            files: { '.artifacts/lib/lib-1.0.0.tgz': 'archive', 'lib/package.json': Formatter.formatJson(manifest) },
            tags: [`lib@${version}`],
            release: { ...independent, projects: ['lib'], releaseTag: { strictPreid: false }, version: { currentVersionResolverMetadata: { registry: `http://127.0.0.1:${address.port}/` } } },
            options: { commands: [pushed] },
        });

        expect([outcome.published, matchError(Schema.Struct({ message: Schema.Literal(`${manifest.name}@${version}: npm registry lookup failed`) }))(outcome.failure)]).toStrictEqual([published, isRefused]);
    });
});
