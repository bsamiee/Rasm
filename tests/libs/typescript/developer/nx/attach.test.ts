import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { attach } from '@rasm/nx/executors/attach/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCHIVE_CONTENT = 'archive';
const ARCHIVE_DIGEST = `sha256:${hash('sha256', Buffer.from(ARCHIVE_CONTENT))}`;

const rhino = {
    'rhino/marker-1.2.4-rh8-any.yak': ARCHIVE_CONTENT,
    'rhino/project.json': Formatter.formatJson({
        name: 'marker',
        targets: {
            pack: { executor: 'nx:noop', outputs: ['{projectRoot}/*.yak'] },
            attach: { executor: '@rasm/nx:attach', dependsOn: ['pack'], inputs: [{ dependentTasksOutputFiles: '**/*' }] },
        },
    }),
};

const releaseJson = (tag: string, pages: readonly (readonly { readonly name: string; readonly digest: string | null }[])[] = [[]], isDraft = true) => Formatter.formatJson(pages.map((nodes) => ({ data: { repository: { release: { tagName: tag, isDraft, releaseAssets: { nodes } } } } })));

const noReleaseJson = Formatter.formatJson([{ data: { repository: { release: null } } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('baseGraph', { scope: 'file' }, ({ fileWorkspace }) => fileWorkspace.write(rhino).graph({}))
    .extend(
        'released',
        ({ workspace, baseGraph }) =>
            (files: Readonly<Record<string, string>>, tags: readonly string[], { release = { projects: ['*'], projectsRelationship: 'independent' }, lookup = `printf '%s\\n' '${releaseJson('marker@1.2.4')}'` }: { readonly release?: object | undefined; readonly lookup?: string } = {}) => {
                Workspace.prependPath(join(workspace.root, '.bin'), { gh: String.raw`[ "$1 $2 $3 $4" = 'api graphql --paginate --slurp' ] && { ${lookup}; exit; }; printf '%s\n' "$@" > "$(dirname "$0")/../gh.txt"` });
                const git = workspace.write({ '.gitignore': '.bin\n.artifacts\n*.yak\n*.txt\n', 'nx.json': Formatter.formatJson({ release }), ...files }).committed(...tags);
                return { graph: baseGraph, git, recorded: (file: string) => (existsSync(join(workspace.root, file)) ? readFileSync(join(workspace.root, file), 'utf-8').trim().split('\n') : []) };
            },
    );

describe('attach executor', () => {
    test.for([
        { case: 'its own tag', tags: ['other@2.0.0', 'marker@1.2.4'], release: undefined, uploaded: ['release', 'upload', 'marker@1.2.4', 'rhino/marker-1.2.4-rh8-any.yak'] },
        { case: 'only the tag of another project', tags: ['other@2.0.0'], release: undefined, uploaded: [] },
        { case: 'tag created by fixed releaseTag.pattern', tags: ['v1.2.4'], release: { projects: ['marker'], releaseTag: { pattern: 'v{version}' } }, uploaded: ['release', 'upload', 'v1.2.4', 'rhino/marker-1.2.4-rh8-any.yak'] },
        {
            case: 'tag created by group pattern naming its group',
            tags: ['tools/marker@1.2.4'],
            release: { groups: { tools: { projects: ['*'], projectsRelationship: 'independent', releaseTag: { pattern: '{releaseGroupName}/{projectName}@{version}' } } } },
            uploaded: ['release', 'upload', 'tools/marker@1.2.4', 'rhino/marker-1.2.4-rh8-any.yak'],
        },
        {
            case: 'prerelease only under release tag stating strictPreid false',
            tags: ['marker@1.2.4-beta.1'],
            release: { projects: ['*'], projectsRelationship: 'independent', releaseTag: { strictPreid: false } },
            uploaded: ['release', 'upload', 'marker@1.2.4-beta.1', 'rhino/marker-1.2.4-rh8-any.yak'],
        },
        { case: 'prerelease only under default strict preid reading stable tags only', tags: ['marker@1.2.4-beta.1'], release: undefined, uploaded: [] },
    ])('uploads absent packed files without --clobber where HEAD holds $case: $uploaded', async ({ tags, release, uploaded }, { workspace, released }) => {
        const { graph, recorded } = released(rhino, tags, { release, lookup: `printf '%s\\n' '${releaseJson(tags.at(-1) ?? '')}'` });

        await attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }));

        expect(recorded('gh.txt')).toStrictEqual(uploaded);
    });

    test.for([
        { case: 'two releases tagged oldest first', tags: ['marker@1.2.3', 'marker@1.2.4'] },
        { case: 'two releases tagged newest first', tags: ['marker@1.2.4', 'marker@1.2.3'] },
        { case: 'prerelease tagged before its release', tags: ['marker@1.2.4-beta.1', 'marker@1.2.4'] },
        { case: 'release tagged before its prerelease', tags: ['marker@1.2.4', 'marker@1.2.4-beta.1'] },
    ])('uploads to the tag of the highest version where HEAD holds $case', async ({ tags }, { workspace, released }) => {
        const { graph, recorded } = released(rhino, tags);

        await attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }));

        expect(recorded('gh.txt')).toStrictEqual(['release', 'upload', 'marker@1.2.4', 'rhino/marker-1.2.4-rh8-any.yak']);
    });

    test('skips an asset whose remote digest matches while uploading only absent assets in the same release', async ({ workspace, released, log }) => {
        const { graph, recorded } = released({ ...rhino, 'rhino/marker-1.2.4-rh9-any.yak': 'second' }, ['marker@1.2.4'], { lookup: `printf '%s\\n' '${releaseJson('marker@1.2.4', [[{ name: 'marker-1.2.4-rh8-any.yak', digest: ARCHIVE_DIGEST }]])}'` });

        vi.stubEnv('RELEASE_CHECKSUMS', join(workspace.root, 'checksums.txt'));
        await attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }));

        expect(recorded('checksums.txt').toSorted()).toStrictEqual([`${hash('sha256', ARCHIVE_CONTENT)}  marker@1.2.4/marker-1.2.4-rh8-any.yak`, `${hash('sha256', 'second')}  marker@1.2.4/marker-1.2.4-rh9-any.yak`].toSorted());
        expect(recorded('gh.txt')).toStrictEqual(['release', 'upload', 'marker@1.2.4', 'rhino/marker-1.2.4-rh9-any.yak']);
        expect(log).toHaveBeenCalledWith(expect.stringContaining('digest matches'));
    });

    test('skips uploading when a later page already holds the matching sha256', async ({ workspace, released, log }) => {
        const { graph, recorded } = released(rhino, ['marker@1.2.4'], { lookup: `printf '%s\\n' '${releaseJson('marker@1.2.4', [[{ name: 'prior.yak', digest: null }], [{ name: 'marker-1.2.4-rh8-any.yak', digest: ARCHIVE_DIGEST }]])}'` });

        await attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }));

        expect(recorded('gh.txt')).toStrictEqual([]);
        expect(log).toHaveBeenCalledWith(expect.stringContaining('digest matches'));
    });

    test.for([
        { case: 'differing digest', digest: 'sha256:0000' },
        { case: 'no digest (null)', digest: null },
    ])('fails without uploading when an existing release asset holds $case', async ({ digest }, { workspace, released }) => {
        const { graph, recorded } = released(rhino, ['marker@1.2.4'], { lookup: `printf '%s\\n' '${releaseJson('marker@1.2.4', [[{ name: 'marker-1.2.4-rh8-any.yak', digest }]])}'` });

        await expect(attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }))).rejects.toThrow(/^Expected "sha256:\w+"\n {2}at \["marker-1\.2\.4-rh8-any\.yak"\]$/u);
        expect(recorded('gh.txt')).toStrictEqual([]);
    });

    test('creates the release of the tag with the packed files where GitHub answers that the tag has none', async ({ workspace, released }) => {
        const { graph, recorded } = released(rhino, ['marker@1.2.4'], { lookup: `printf '%s\\n' '${noReleaseJson}'` });

        await attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }));

        expect(recorded('gh.txt')).toStrictEqual(['release', 'create', 'marker@1.2.4', '--verify-tag', 'rhino/marker-1.2.4-rh8-any.yak']);
    });

    test.for([noReleaseJson, releaseJson('marker@1.2.4', [[]], false)])('requires a draft before recording a release inventory', async (response, { workspace, released }) => {
        vi.stubEnv('RELEASE_CHECKSUMS', join(workspace.root, 'checksums.txt'));
        const { graph, recorded } = released(rhino, ['marker@1.2.4'], { lookup: `printf '%s\\n' '${response}'` });

        await expect(attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }))).rejects.toThrow('Expected a draft release for marker@1.2.4');
        expect(recorded('gh.txt')).toStrictEqual([]);
    });

    test('fails where gh cannot read the release of the tag, and creates and uploads nothing', async ({ workspace, released }) => {
        const { graph, recorded } = released(rhino, ['marker@1.2.4'], { lookup: "echo 'HTTP 401: Bad credentials (https://api.github.com/graphql)' >&2; exit 1" });

        const attached = attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }));

        await expect(attached).rejects.toThrow(/^gh api graphql .+ exited 1: HTTP 401: Bad credentials \(https:\/\/api\.github\.com\/graphql\)$/u);
        expect(recorded('gh.txt')).toStrictEqual([]);
    });

    test('uploads nothing where the project tag sits on an earlier commit than HEAD', async ({ workspace, released }) => {
        const { graph, git, recorded } = released(rhino, ['marker@1.2.4']);
        git('commit', '--quiet', '--allow-empty', '--message', 'later');

        await attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }));

        expect(recorded('gh.txt')).toStrictEqual([]);
    });

    test('previews the upload and release creation without --clobber, stripping dry-run from forwarded words', async ({ workspace, released, log }) => {
        const { graph, recorded } = released(rhino, []);

        await attach({ dryRun: true, __unparsed__: ['--dry-run=true', '--repo', 'owner/marker'] }, workspace.context({ graph, project: 'marker', target: 'attach' }));

        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^would run: gh release upload .+ rhino\/marker-1\.2\.4-rh8-any\.yak --repo owner\/marker\n.+: gh release create .+ --verify-tag rhino\/marker-1\.2\.4-rh8-any\.yak --repo owner\/marker$/u));
        expect(recorded('gh.txt')).toStrictEqual([]);
    });

    test('refuses where the build it depends on wrote no file, naming the task', async ({ workspace, released }) => {
        const { graph } = released({ 'rhino/project.json': rhino['rhino/project.json'] }, ['marker@1.2.4']);

        await expect(attach({}, workspace.context({ graph, project: 'marker', target: 'attach' }))).rejects.toThrow('marker:pack');
    });
});
