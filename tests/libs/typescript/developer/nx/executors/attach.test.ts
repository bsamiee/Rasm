import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { attach } from '@rasm/nx/executors/attach/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const manifest = { 'marker/project.json': Formatter.formatJson({ name: 'marker', targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/*.yak'] }, attach: { executor: '@rasm/nx:attach', dependsOn: ['pack'], inputs: [{ dependentTasksOutputFiles: '**/*' }] } } }) };
const packed = { ...manifest, 'marker/marker-mac.yak': 'archive' };
const matching = { name: 'marker-mac.yak', digest: 'sha256:0eb3e36bfb24dcd9bb1d1bece1531216b59539a8fde17ee80224af0653c92aa3' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const answered = (...releases: readonly (object | null)[]) => `printf '%s\\n' '${Formatter.formatJson(releases.map((release) => ({ data: { repository: { release } } })))}'`;
const holding = (...pages: readonly (readonly { readonly name: string; readonly digest: string | null }[])[]) => answered(...pages.map((nodes) => ({ releaseAssets: { nodes } })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('graph', { scope: 'file' }, ({ fileWorkspace }) => fileWorkspace.write(packed).graph({}))
    .extend('attached', ({ workspace, graph }) => async ({ files = packed, tags = ['marker@1.2.4'], lookup = holding([]), options = {} }: { readonly files?: Readonly<Record<string, string>>; readonly tags?: readonly string[]; readonly lookup?: string; readonly options?: object }) => {
        const sent = join(workspace.root, 'sent.txt');
        workspace
            .commands({ gh: `[ "$1 $2" = 'api graphql' ] && { ${lookup}; exit; }; printf '%s\\n' "$@" > '${sent}'` })
            .write({ '.gitignore': '.bin\n*.yak\n*.txt\n', 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }', ...files })
            .committed(...tags);
        const failure = await attach(options, workspace.context({ graph, project: 'marker', target: 'attach' }))
            .then(() => undefined)
            .catch((error: unknown) => error);
        return { failure, sent: existsSync(sent) ? readFileSync(sent, 'utf-8').trim().split('\n') : [] };
    });

describe('attach executor', () => {
    test.for([
        { case: 'uploads the packed files the release lacks', stated: {}, sent: ['release', 'upload', 'marker@1.2.4', 'marker/marker-mac.yak'] },
        { case: 'uploads only what the release lacks beside a file it holds unchanged', stated: { files: { ...packed, 'marker/marker-win.yak': 'second' }, lookup: holding([matching]) }, sent: ['release', 'upload', 'marker@1.2.4', 'marker/marker-win.yak'] },
        { case: 'uploads nothing where a later page of the release holds the file unchanged', stated: { lookup: holding([{ name: 'earlier.yak', digest: null }], [matching]) }, sent: [] },
        { case: 'creates the release from the packed files where the tag has none', stated: { lookup: answered(null) }, sent: ['release', 'create', 'marker@1.2.4', '--verify-tag', 'marker/marker-mac.yak'] },
        { case: 'uploads nothing where HEAD holds no tag of the project', stated: { tags: ['other@2.0.0'] }, sent: [] },
    ])('$case', async ({ stated, sent }, { attached }) => {
        await expect(attached(stated)).resolves.toStrictEqual({ failure: undefined, sent });
    });

    test.for([
        { case: 'the release holds the file with another digest', stated: { lookup: holding([{ ...matching, digest: 'sha256:0000' }]) }, reason: /at \["marker-mac\.yak"\]$/v },
        { case: 'the release holds the file without a digest', stated: { lookup: holding([{ ...matching, digest: null }]) }, reason: /at \["marker-mac\.yak"\]$/v },
        { case: 'gh cannot read the release', stated: { lookup: "echo 'HTTP 401: Bad credentials' >&2; exit 1" }, reason: / exited 1: HTTP 401: Bad credentials$/v },
        { case: 'the pack it depends on wrote no file', stated: { files: manifest }, reason: /marker:pack/v },
    ])('fails without sending a file where $case', async ({ stated, reason }, { attached }) => {
        const { failure, sent } = await attached(stated);

        expect(failure).toSatisfy(matchError(reason));
        expect(sent).toStrictEqual([]);
    });

    test('previews the upload and the release it would create without a tag, forwarding every word but dry-run', async ({ attached, log }) => {
        const { failure, sent } = await attached({ tags: [], options: { dryRun: true, __unparsed__: ['--dry-run=true', '--repo', 'owner/marker'] } });

        expect([failure, sent]).toStrictEqual([undefined, []]);
        expect(log).toHaveBeenCalledWith(expect.stringMatching(/ gh release upload .+ marker\/marker-mac\.yak --repo owner\/marker\n.+ gh release create .+ --verify-tag marker\/marker-mac\.yak --repo owner\/marker$/v));
    });
});
