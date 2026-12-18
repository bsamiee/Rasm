import { Release } from '@rasm/nx/release';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { DateTime, Formatter, Option, Record, SemVer } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const project = { 'marker/project.json': '{ "name": "marker" }' };
const independent = { projects: ['*'], projectsRelationship: 'independent' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseVersion = (raw: string) => SemVer.parse(raw).pipe(Option.getSuccess, Option.getOrThrow);

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it.extend('graph', { scope: 'file' }, ({ fileWorkspace }) => fileWorkspace.write(project).graph({}));

describe('Release.tag', () => {
    test.for([
        { case: 'its tag and the tag of another project', tags: ['other@2.0.0', 'marker@1.2.4'], release: independent, found: { tag: 'marker@1.2.4', extractedVersion: '1.2.4' } },
        { case: 'only the tag of another project', tags: ['other@2.0.0'], release: independent, found: undefined },
        { case: 'no tag', tags: [], release: independent, found: undefined },
        { case: 'a tag in the pattern of the release', tags: ['v1.2.4'], release: { projects: ['marker'], releaseTag: { pattern: 'v{version}' } }, found: { tag: 'v1.2.4', extractedVersion: '1.2.4' } },
        { case: 'a tag in the pattern of its release group', tags: ['tools/marker@1.2.4'], release: { groups: { tools: { projects: ['*'], projectsRelationship: 'independent', releaseTag: { pattern: '{releaseGroupName}/{projectName}@{version}' } } } }, found: { tag: 'tools/marker@1.2.4', extractedVersion: '1.2.4' } },
        { case: 'a prerelease tag the release accepts', tags: ['marker@1.2.4-beta.1'], release: { ...independent, releaseTag: { strictPreid: false } }, found: { tag: 'marker@1.2.4-beta.1', extractedVersion: '1.2.4-beta.1' } },
        { case: 'a prerelease tag a strict release refuses', tags: ['marker@1.2.4-beta.1'], release: { ...independent, releaseTag: { strictPreid: true } }, found: undefined },
        { case: 'two releases tagged oldest first', tags: ['marker@1.2.9', 'marker@1.2.10'], release: independent, found: { tag: 'marker@1.2.10', extractedVersion: '1.2.10' } },
        { case: 'two releases tagged newest first', tags: ['marker@1.2.10', 'marker@1.2.9'], release: independent, found: { tag: 'marker@1.2.10', extractedVersion: '1.2.10' } },
        { case: 'a release tagged before its prerelease', tags: ['marker@1.2.4', 'marker@1.2.4-beta.1'], release: independent, found: { tag: 'marker@1.2.4', extractedVersion: '1.2.4' } },
        { case: 'a release tagged after its prerelease', tags: ['marker@1.2.4-beta.1', 'marker@1.2.4'], release: independent, found: { tag: 'marker@1.2.4', extractedVersion: '1.2.4' } },
    ])('finds $found.tag where HEAD holds $case', async ({ tags, release, found }, { workspace, graph }) => {
        workspace.write({ ...project, 'nx.json': Formatter.formatJson({ release }) }).committed(...tags);

        await expect(Runtime(Release.tag(workspace.context({ graph, project: 'marker', target: 'attach' })))).resolves.toStrictEqual(Option.fromUndefinedOr(found));
    });

    test('finds no tag where the project was tagged on the commit before HEAD', async ({ workspace, graph }) => {
        const git = workspace.write({ ...project, 'nx.json': Formatter.formatJson({ release: independent }) }).committed('marker@1.2.4');
        git('commit', '--quiet', '--allow-empty', '--message', 'later');

        await expect(Runtime(Release.tag(workspace.context({ graph, project: 'marker', target: 'attach' })))).resolves.toStrictEqual(Option.none());
    });
});

describe('Release.selectNewest', () => {
    test.for([
        { case: 'a later release', published: { '1.0.0': '2026-06-01', '1.0.5': '2026-06-10' }, newest: '1.0.5' },
        { case: 'releases a string order would reverse', published: { '1.10.0': '2026-06-20', '1.0.0': '2026-06-01', '1.9.0': '2026-06-10' }, newest: '1.10.0' },
        { case: 'a higher prerelease published after the current release', published: { '1.0.0': '2026-06-01', '1.0.5': '2026-06-10', '1.1.0-rc.1': '2026-06-15' }, newest: '1.1.0-rc.1' },
        { case: 'a higher prerelease published before the current release', published: { '1.0.0': '2026-06-01', '1.2.0-alpha.1': '2026-05-01' }, newest: undefined },
        { case: 'a prerelease built from a commit', published: { '1.0.0': '2026-06-01', '1.1.0-g1a2b3c4': '2026-07-01' }, newest: undefined },
        { case: 'a prerelease while the current release was never published', published: { '1.1.0-rc.1': '2026-06-15' }, newest: '1.1.0-rc.1' },
        { case: 'the current and older releases alone', published: { '1.0.0': '2026-06-01', '0.9.0': '2026-06-02' }, newest: undefined },
        { case: 'no release', published: {}, newest: undefined },
    ])('moves 1.0.0 to $newest given $case', ({ published, newest }) => {
        const releases = Record.toEntries<string, string>(published).map(([version, at]) => ({ version: parseVersion(version), published: DateTime.makeUnsafe(at) }));

        const selected = Release.selectNewest(parseVersion('1.0.0'), releases);

        expect(Option.map(selected, ({ version }) => SemVer.format(version))).toStrictEqual(Option.fromUndefinedOr(newest));
    });
});

describe('Release.latestSemver', () => {
    test.for([
        { versions: ['1.9.0', '1.10.0', '1.10.0-rc.1'], latest: '1.10.0' },
        { versions: ['nightly', '1.0.0-rc.1', '01.2.3'], latest: '1.0.0-rc.1' },
        { versions: ['nightly'], latest: undefined },
        { versions: [], latest: undefined },
    ])('reads $latest from $versions', ({ versions, latest }) => {
        expect(Release.latestSemver(versions, 'registry')?.currentVersion).toBe(latest);
    });
});
