import type { ProjectGraph } from '@nx/devkit';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { buildFolders, cmake, library, preset, presets, root, workflows } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const core = { ...root('core'), ...library('core') };
const system = `\${hostSystemName}`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const on = (name: string) => ({ type: 'equals', lhs: system, rhs: name });

const tags = (graph: ProjectGraph, project: string) => graph.nodes[project]?.data.tags?.filter((tag) => tag.startsWith('os:'));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('condition of a configure preset', () => {
    it.for([
        { case: 'no condition', condition: undefined, platforms: [] },
        { case: 'null', condition: null, platforms: [] },
        { case: 'true', condition: true, platforms: [] },
        { case: 'a const', condition: { type: 'const', value: true }, platforms: [] },
        { case: 'equals on a host', condition: on('Darwin'), platforms: ['os:darwin'] },
        { case: 'equals between literals', condition: { type: 'equals', lhs: 'a', rhs: 'a' }, platforms: [] },
        { case: 'notEquals', condition: { type: 'notEquals', lhs: system, rhs: 'Windows' }, platforms: ['os:darwin', 'os:linux'] },
        { case: 'inList', condition: { type: 'inList', string: system, list: ['Darwin', 'Windows'] }, platforms: ['os:darwin', 'os:win32'] },
        { case: 'notInList', condition: { type: 'notInList', string: system, list: ['Darwin', 'Windows'] }, platforms: ['os:linux'] },
        { case: 'matches', condition: { type: 'matches', string: system, regex: '^(Darwin|Linux)$' }, platforms: ['os:darwin', 'os:linux'] },
        { case: 'notMatches', condition: { type: 'notMatches', string: system, regex: '^(Darwin|Linux)$' }, platforms: ['os:win32'] },
        { case: 'anyOf', condition: { type: 'anyOf', conditions: [on('Linux'), on('Windows')] }, platforms: ['os:linux', 'os:win32'] },
        {
            case: 'allOf',
            condition: {
                type: 'allOf',
                conditions: [
                    { type: 'not', condition: on('Linux') },
                    { type: 'not', condition: on('Windows') },
                ],
            },
            platforms: ['os:darwin'],
        },
        { case: 'not', condition: { type: 'not', condition: on('Darwin') }, platforms: ['os:linux', 'os:win32'] },
        { case: 'the path list separator', condition: { type: 'equals', lhs: `\${pathListSep}`, rhs: ';' }, platforms: ['os:win32'] },
        { case: 'the preset name', condition: { type: 'equals', lhs: `\${presetName}`, rhs: 'default' }, platforms: [] },
        { case: 'the generator', condition: { type: 'equals', lhs: `\${generator}`, rhs: 'Ninja' }, platforms: [] },
        { case: 'a variable the preset sets', condition: { type: 'equals', lhs: '$env{HELD}', rhs: 'Linux' }, platforms: ['os:linux'] },
    ])('tags a member os:<platform> for each platform it holds on alone, $platforms for $case', async ({ condition, platforms }, { workspace }) => {
        const graph = await workspace.write({ ...core, 'CMakePresets.json': presets([preset('default', { condition, environment: { HELD: system } })]) }).graph(cmake);

        expect(tags(graph, 'core')).toStrictEqual(platforms);
    });

    it.for([
        { case: 'a backslash making its next character literal', condition: { type: 'matches', string: system, regex: String.raw`Win\dows` }, platforms: ['os:win32'] },
        { case: 'braces as literals', condition: { type: 'notMatches', string: system, regex: 'Linux{0}' }, platforms: [] },
        { case: 'a leading ] as a member of its class', condition: { type: 'matches', string: system, regex: '[]D]arwin' }, platforms: ['os:darwin'] },
        { case: 'a backslash as a member of its class', condition: { type: 'matches', string: String.raw`a\b`, regex: String.raw`^a[\d]b$` }, platforms: [] },
        { case: 'a period matching a newline', condition: { type: 'matches', string: 'a\nb', regex: '^a.b$' }, platforms: [] },
    ])('matches a pattern as cmsys reads it, $case', async ({ condition, platforms }, { workspace }) => {
        const graph = await workspace.write({ ...core, 'CMakePresets.json': presets([preset('default', { condition })]) }).graph(cmake);

        expect(tags(graph, 'core')).toStrictEqual(platforms);
    });

    it.for([
        { case: 'the process environment', condition: { type: 'equals', lhs: '$env{HOME}', rhs: '/' }, undecided: '$env{HOME}' },
        { case: 'the parent environment', condition: { type: 'equals', lhs: 'a', rhs: '$penv{HOME}' }, undecided: '$penv{HOME}' },
        { case: 'a macro cmake defines none of', condition: { type: 'inList', string: 'a', list: ['b', `\${absent}`] }, undecided: `\${absent}` },
        { case: 'a pattern no regular expression compiles', condition: { type: 'matches', string: system, regex: '(Darwin' }, undecided: '(Darwin' },
        {
            case: 'the process environment after a term leaving the decision open',
            condition: {
                type: 'anyOf',
                conditions: [
                    { type: 'const', value: false },
                    { type: 'equals', lhs: '$env{HOME}', rhs: '/' },
                ],
            },
            undecided: '$env{HOME}',
        },
    ])('fails the graph where it reads $case, naming the text no machine decides alike', async ({ condition, undecided }, { workspace }) => {
        const read = workspace.write({ ...core, 'CMakePresets.json': presets([preset('default', { condition })]) }).graph(cmake);

        await expect(read).rejects.toSatisfy(refused(new RegExp(`^CMakePresets\\.json conditions configure preset default on ${RegExp.escape(undecided)}, which this plugin cannot evaluate alike on every machine of a platform$`, 'u')));
    });

    it.for([
        { type: 'anyOf', deciding: true },
        { type: 'allOf', deciding: false },
    ])('reads no term of $type after one of value $deciding, as cmake stops there', async ({ type, deciding }, { workspace }) => {
        const condition = {
            type,
            conditions: [
                { type: 'const', value: deciding },
                { type: 'equals', lhs: '$env{HOME}', rhs: '/' },
            ],
        };

        const graph = await workspace.write({ ...core, 'CMakePresets.json': presets([preset('decided', { condition }), preset('second')]) }).graph(cmake);

        expect(buildFolders(graph, 'core').includes('build/decided/core')).toBe(deciding);
    });

    it.for([
        { case: 'its own over the one it inherits', child: { inherits: 'darwin', condition: on('Linux') }, platforms: ['os:linux'] },
        { case: 'the one it inherits where it states none', child: { inherits: 'darwin' }, platforms: ['os:darwin'] },
        { case: 'the one its parent inherits', child: { inherits: 'middle' }, platforms: ['os:darwin'] },
        { case: 'that of its first parent holding one', child: { inherits: ['plain', 'darwin', 'windows'] }, platforms: ['os:darwin'] },
        { case: 'none where it states null', child: { inherits: 'darwin', condition: null }, platforms: [] },
        { case: 'none where its parent states null, which passes on no condition', child: { inherits: 'cleared' }, platforms: [] },
    ])('is $case', async ({ child, platforms }, { workspace }) => {
        const inheriting = [preset('default', child), { name: 'plain' }, { name: 'darwin', condition: on('Darwin') }, { name: 'windows', condition: on('Windows') }, { name: 'middle', inherits: 'darwin' }, { name: 'cleared', inherits: 'darwin', condition: null }];

        const graph = await workspace.write({ ...core, 'CMakePresets.json': presets(inheriting, { workflowPresets: workflows('default') }) }).graph(cmake);

        expect(tags(graph, 'core')).toStrictEqual(platforms);
    });

    it('leaves a workflow holding on no platform out of every member', async ({ workspace }) => {
        const graph = await workspace.write({ ...core, 'CMakePresets.json': presets([preset('never', { condition: false }), preset('nowhere', { condition: on('FreeBSD') }), preset('default')]) }).graph(cmake);

        expect(buildFolders(graph, 'core')).toStrictEqual(['build/default/core']);
    });

    it('infers no project of a tree whose every workflow holds on no platform', async ({ workspace }) => {
        const graph = await workspace.write({ ...core, 'CMakePresets.json': presets([preset('never', { condition: false })]) }).graph(cmake);

        expect(graph.nodes).toStrictEqual({});
    });
});

describe('tags', () => {
    it('take os:<platform> from the default workflow of each member alone', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...root('host', 'plain'),
                ...library('host', 'find_package(Sdk REQUIRED)'),
                ...library('plain'),
                'CMakePresets.json': presets([preset('portable', { cacheVariables: { CMAKE_DISABLE_FIND_PACKAGE_Sdk: true } }), preset('hosted', { condition: on('Darwin') })]),
            })
            .graph(cmake);

        expect([tags(graph, 'host'), tags(graph, 'plain')]).toStrictEqual([['os:darwin'], []]);
    });

    it('take technology:cmake on a member that compiles and on no project holding a vcpkg manifest alone', async ({ workspace }) => {
        const manifest = '{ "name": "fixture", "dependencies": [] }\n';

        const graph = await workspace.write({ ...root('core', 'docs'), ...library('core'), 'docs/CMakeLists.txt': 'project(docs NONE)\n', 'docs/vcpkg.json': manifest, 'vcpkg.json': manifest, 'CMakePresets.json': presets([preset('default')]) }).graph(cmake);

        expect(['core', 'docs', 'Fixture'].map((project) => graph.nodes[project]?.data.tags)).toStrictEqual([['technology:cmake'], [], []]);
    });
});
