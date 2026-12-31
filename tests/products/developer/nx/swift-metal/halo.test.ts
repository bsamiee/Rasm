import { globSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { it } from '@rasm/testing-nx/package-clients';
import { Array, Duration, Option, Schema, Struct } from 'effect';
import { expect } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const summary = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct(Struct.Record(['passedTests', 'totalTestCount'], Schema.Int))));

// --- [TESTS] ---------------------------------------------------------------------------

it('builds a package shader from a generated include and draws its fixed and varied forms on the Metal host', { timeout: Duration.toMillis('45 minutes') }, async ({ workspace, client }) => {
    client.stage();
    client.hosted();
    const graph = await workspace.graph(swiftPlugin, { outputPath: 'dist' });
    const prepare = { graph, project: 'Halo-Package', target: 'build-for-testing' };
    const host = { graph, project: 'HaloMetalTests', target: 'test-host' };
    const { commands } = await workspace.targetOptions(runExecutor.options, prepare);
    const { checks, results } = await workspace.targetOptions(runExecutor.options, host);

    expect(graph.nodes[host.project]?.data.targets?.[host.target]).toMatchObject({ cache: false, parallelism: false });
    expect(graph.nodes[prepare.project]?.data.targets?.['test']).toBeUndefined();
    expect(Option.getOrThrow(Array.head(checks ?? []))).toContain('-only-testing:HaloMetalTests');

    const command = Option.getOrThrow(Array.head(commands));
    const derived = resolve(workspace.root, Option.getOrThrow(Array.head(command.filter((_, index) => command[index - 1] === '-derivedDataPath'))));

    await expect(workspace.execute(runExecutor, prepare)).resolves.toMatchObject({ success: true });
    await expect(workspace.execute(runExecutor, host)).resolves.toMatchObject({ success: true });

    const directory = Option.getOrThrow(Array.head(results ?? []));
    const report = await workspace.run('xcrun', ['xcresulttool', 'get', 'test-results', 'summary', '--path', resolve(workspace.root, directory, '1.xcresult'), '--compact']);

    expect(summary(report.stdout)).toStrictEqual({ passedTests: 3, totalTestCount: 3 });

    const library = join(derived, Option.getOrThrow(Array.head(globSync('**/Halos/**/default.metallib', { cwd: derived }))));
    const source = join(derived, Option.getOrThrow(Array.head(globSync('**/Halos/**/ShaderInterface.swift', { cwd: derived }))));
    const bytes = readFileSync(library);
    const sourceStamp = statSync(source, { bigint: true }).mtimeNs;
    rmSync(library);

    await expect(workspace.execute(runExecutor, prepare)).resolves.toMatchObject({ success: true });
    expect(readFileSync(library)).toStrictEqual(bytes);
    expect(statSync(source, { bigint: true }).mtimeNs).toBe(sourceStamp);

    writeFileSync(join(client.root, 'Shade.txt'), 'constant float radiusScale = 0.9F;\n');

    await expect(workspace.execute(runExecutor, prepare)).resolves.toMatchObject({ success: true });
    expect(readFileSync(library)).not.toStrictEqual(bytes);
});
