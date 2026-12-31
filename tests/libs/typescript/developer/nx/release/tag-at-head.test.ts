import { tagAtHead } from '@rasm/nx/release/tag-at-head';
import { NxRuntime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const independent = { projects: ['*'], projectsRelationship: 'independent' };
const project = { 'marker/project.json': '{ "name": "marker" }' };

const test = Workspace.it.extend('graph', { scope: 'file' }, ({ fileWorkspace }) => fileWorkspace.write(project).graph({}));

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { case: 'its tag and the tag of another project', tags: ['other@2.0.0', 'marker@1.2.4'], release: independent, expected: { tag: 'marker@1.2.4', extractedVersion: '1.2.4' } },
    { case: 'only the tag of another project', tags: ['other@2.0.0'], release: independent, expected: undefined },
    { case: 'no tag', tags: [], release: independent, expected: undefined },
    { case: 'a tag in the pattern of the release', tags: ['v1.2.4'], release: { projects: ['marker'], releaseTag: { pattern: 'v{version}' } }, expected: { tag: 'v1.2.4', extractedVersion: '1.2.4' } },
    { case: 'a tag in the pattern of its release group', tags: ['tools/marker@1.2.4'], release: { groups: { tools: { projects: ['*'], projectsRelationship: 'independent', releaseTag: { pattern: '{releaseGroupName}/{projectName}@{version}' } } } }, expected: { tag: 'tools/marker@1.2.4', extractedVersion: '1.2.4' } },
    { case: 'a prerelease tag the release accepts', tags: ['marker@1.2.4-beta.1'], release: { ...independent, releaseTag: { strictPreid: false } }, expected: { tag: 'marker@1.2.4-beta.1', extractedVersion: '1.2.4-beta.1' } },
    { case: 'a prerelease tag a strict release refuses', tags: ['marker@1.2.4-beta.1'], release: { ...independent, releaseTag: { strictPreid: true } }, expected: undefined },
    { case: 'two releases whose tag names sort differently from their versions', tags: ['marker@1.2.10', 'marker@1.2.9'], release: independent, expected: { tag: 'marker@1.2.10', extractedVersion: '1.2.10' } },
    { case: 'a release and its prerelease', tags: ['marker@1.2.4', 'marker@1.2.4-beta.1'], release: independent, expected: { tag: 'marker@1.2.4', extractedVersion: '1.2.4' } },
])('finds $expected.tag where HEAD holds $case', async ({ tags, release, expected }, { workspace, graph }) => {
    workspace.write({ ...project, 'nx.json': Formatter.formatJson({ release }) }).committed(...tags);

    await expect(NxRuntime(tagAtHead(workspace.context({ graph, project: 'marker', target: 'attach' }), { dryRun: true }))).resolves.toStrictEqual(Option.fromUndefinedOr(expected));
});

test('ends a run that is no dry run where the project was tagged on the commit before HEAD, naming the project', async ({ workspace, graph }) => {
    const git = workspace.write({ ...project, 'nx.json': Formatter.formatJson({ release: independent }) }).committed('marker@1.2.4');
    git('commit', '--quiet', '--allow-empty', '--message', 'later');

    await expect(NxRuntime(tagAtHead(workspace.context({ graph, project: 'marker', target: 'attach' }), { dryRun: false }))).rejects.toThrow('skipped marker: no tag at HEAD');
});
