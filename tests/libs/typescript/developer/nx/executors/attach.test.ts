import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { attachExecutor } from '@rasm/nx/executors/attach/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const manifest = { 'marker/project.json': Formatter.formatJson({ name: 'marker', targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/*.yak'] }, attach: { executor: '@rasm/nx:attach', dependsOn: ['pack'], inputs: [{ dependentTasksOutputFiles: '**/*' }] } } }) };
const matching = { name: 'marker-mac.yak', digest: 'sha256:0eb3e36bfb24dcd9bb1d1bece1531216b59539a8fde17ee80224af0653c92aa3' };
const packed = { ...manifest, 'marker/marker-mac.yak': 'archive' };

const answered = (...releases: readonly (object | null)[]) => `printf '%s\\n' '${Formatter.formatJson(releases.map((release) => ({ data: { repository: { release } } })))}'`;
const holding = (...pages: readonly (readonly { readonly name: string; readonly digest: string | null }[])[]) => answered(...pages.map((nodes) => ({ releaseAssets: { nodes } })));

const test = Workspace.it
    .extend('printed', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('graph', { scope: 'file' }, ({ fileWorkspace }) => fileWorkspace.write(packed).graph({}))
    .extend('runAttach', ({ workspace, graph, printed }) => async ({ files = packed, tags = ['marker@1.2.4'], lookup = holding([]), options = {} }: { readonly files?: Readonly<Record<string, string>>; readonly tags?: readonly string[]; readonly lookup?: string; readonly options?: object }) => {
        const ghArguments = join(workspace.root, 'sent.txt');
        workspace
            .commands({ gh: `[ "$1 $2" = 'api graphql' ] && { ${lookup}; exit; }; printf '%s\\n' "$@" > '${ghArguments}'` })
            .write({ '.gitignore': '.bin\n*.yak\n*.txt\n', 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }', ...files })
            .committed(...tags);

        const failure = await attachExecutor(options, workspace.context({ graph, project: 'marker', target: 'attach' }))
            .then(() => undefined)
            .catch((error: unknown) => error);

        return { failure, ghArguments: existsSync(ghArguments) ? readFileSync(ghArguments, 'utf-8').trim().split('\n') : [], printed: printed.mock.calls.flat() };
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('attach executor', () => {
    test.for([
        { case: 'uploads the packed files the release lacks', input: {}, ghArguments: ['release', 'upload', 'marker@1.2.4', 'marker/marker-mac.yak'], printed: [] },
        {
            case: 'uploads only what the release lacks beside a file it holds unchanged',
            input: { files: { ...packed, 'marker/marker-win.yak': 'second' }, lookup: holding([matching]) },
            ghArguments: ['release', 'upload', 'marker@1.2.4', 'marker/marker-win.yak'],
            printed: ['skipped marker-mac.yak on marker@1.2.4: digest matches'],
        },
        { case: 'matches a file by its exact name on a later release page', input: { lookup: holding([{ name: `old-${matching.name}`, digest: null }], [matching]) }, ghArguments: [], printed: ['skipped marker-mac.yak on marker@1.2.4: digest matches'] },
        { case: 'creates the release from the packed files where the tag has none', input: { lookup: answered(null) }, ghArguments: ['release', 'create', 'marker@1.2.4', '--verify-tag', 'marker/marker-mac.yak'], printed: [] },
        { case: 'uploads nothing where HEAD holds no tag of the project', input: { tags: ['other@2.0.0'] }, ghArguments: [], printed: ['skipped marker: no tag at HEAD'] },
    ])('$case', async ({ input, ghArguments, printed }, { runAttach }) => {
        await expect(runAttach(input)).resolves.toStrictEqual({ failure: undefined, ghArguments, printed });
    });

    test.for([
        { case: 'the release holds the file with another digest', input: { lookup: holding([{ ...matching, digest: 'sha256:0000' }]) }, reason: /at \["marker-mac\.yak"\]$/v },
        { case: 'the release holds the file without a digest', input: { lookup: holding([{ ...matching, digest: null }]) }, reason: /at \["marker-mac\.yak"\]$/v },
        { case: 'gh cannot read the release', input: { lookup: "echo 'HTTP 401: Bad credentials' >&2; exit 1" }, reason: / exited 1: HTTP 401: Bad credentials$/v },
        { case: 'the pack it depends on wrote no file', input: { files: manifest }, reason: /marker:pack/v },
    ])('fails without sending a file where $case', async ({ input, reason }, { runAttach }) => {
        const { failure, ghArguments, printed } = await runAttach(input);

        expect(failure).toSatisfy(matchError(reason));
        expect({ ghArguments, printed }).toStrictEqual({ ghArguments: [], printed: [] });
    });

    test('previews the upload and the release it would create without a tag, forwarding every word but dry-run', async ({ runAttach }) => {
        const { failure, ghArguments, printed } = await runAttach({ tags: [], options: { dryRun: true, __unparsed__: ['--dry-run=true', '--repo', 'owner/marker'] } });

        expect([failure, ghArguments]).toStrictEqual([undefined, []]);
        expect(printed).toStrictEqual([expect.stringMatching(/ gh release upload .+ marker\/marker-mac\.yak --repo owner\/marker\n.+ gh release create .+ --verify-tag marker\/marker-mac\.yak --repo owner\/marker$/v)]);
    });
});
