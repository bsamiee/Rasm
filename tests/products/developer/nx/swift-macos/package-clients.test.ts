import { globSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { it } from '@rasm/testing-nx/package-clients';
import { Array, Duration, Option, Record, Schema } from 'effect';
import { expect } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeObject = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.JsonObject));
const decodeRows = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Array(Schema.JsonObject)));

// --- [FIXTURES] ------------------------------------------------------------------------

const timeout = Duration.toMillis('45 minutes');
const lime = { name: 'lime', size: Math.fround(0.0005), tint: [0.75, 0.5, 0.25, 1] };
const surface = { frame: 48, body: 72, lime, presets: [lime] };

const test = it.extend('build', ({ client, workspace }) => async () => {
    const graph = await workspace.graph(swiftPlugin);
    const project = Option.getOrThrow(Array.head(Record.values(graph.nodes).filter((node) => node.data.root === client.client && node.data.targets?.['build'] !== undefined)));
    const task = { graph, project: project.name, target: 'build', configuration: 'debug' };
    const { commands } = await workspace.targetOptions(runExecutor.options, task);
    const command = Option.getOrThrow(Array.head(commands));
    const scratch = resolve(workspace.root, Option.getOrThrow(Array.head(command.filter((_, index) => command[index - 1] === '--scratch-path'))));

    await workspace.execute(runExecutor, task);
    const { text } = await workspace.run(join(SwiftPackage.binPath(scratch, 'Debug'), 'PackageReader'), [], { cwd: client.root });
    return { task, scratch, reading: decodeObject(text) };
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { route: 'its own package and headers of the color library', selection: { rendering: false, headers: 'Color' } },
    { route: 'the package of its tools', selection: { rendering: false, local: true } },
] as const)('a client without the renderer reads a native module and its presets from $route', { timeout }, async ({ selection }, { client, build }) => {
    client.stage(selection);

    const { reading } = await build();

    expect(reading).toMatchObject(surface);
    expect(decodeRows(reading['listing']).map((row) => row['path'])).toStrictEqual(['grain', 'grain.size', 'tint']);
});

test('an outside Swift package builds a native import, preset, interface digest and shader from this checkout', { timeout }, async ({ client, workspace, build }) => {
    client.stage();
    const { task, scratch, reading } = await build();

    expect(reading).toMatchObject({ ...surface, mesh: 72, reach: 8, glyphSize: 120, glyphAlignment: 4, outline: 80, preservedHalo: true, preservedImageHalo: true, openedWithoutCatalog: false });
    expect(decodeRows(reading['listing']).map((row) => row['path'])).toStrictEqual(['grain', 'grain.size', 'tint']);
    expect(reading['meshes']).toBeTypeOf('string');
    expect(reading['denoising']).toBeTypeOf('string');

    const plugins = join(scratch, 'plugins/outputs');
    const find = (file: string) => join(plugins, Option.getOrThrow(Array.head(globSync(`**/Halos/**/${file}`, { cwd: plugins }))));
    const source = find('ShaderInterface.swift');
    const library = find('default.metallib');
    const include = find('Shade.inc');
    const generated = readFileSync(source, 'utf-8');
    const bytes = readFileSync(library);

    expect(generated).toMatch(/shaderInterfaceDigest.*0x[\da-f]{16}/v);
    expect(bytes.byteLength).toBeGreaterThan(0);
    expect(readFileSync(include)).toStrictEqual(readFileSync(join(client.root, 'Shade.txt')));

    const stamp = (file: string) => statSync(file, { bigint: true }).mtimeNs;
    const before = [stamp(source), stamp(library)];
    writeFileSync(join(dirname(include), 'Stale.inc'), '#error stale sibling\n');

    await expect(workspace.execute(runExecutor, task)).resolves.toMatchObject({ success: true });
    expect([stamp(source), stamp(library)]).toStrictEqual(before);

    rmSync(library);

    await expect(workspace.execute(runExecutor, task)).resolves.toMatchObject({ success: true });
    expect(readFileSync(library)).toStrictEqual(bytes);
    expect(stamp(source)).toBe(before[0]);

    const compiled = stamp(library);
    rmSync(source);

    await expect(workspace.execute(runExecutor, task)).resolves.toMatchObject({ success: true });
    expect(readFileSync(source, 'utf-8')).toBe(generated);
    expect(stamp(library)).toBe(compiled);

    const digested = stamp(source);
    writeFileSync(join(client.root, 'Shade.txt'), 'constant float radiusScale = 0.9F;\n');

    await expect(workspace.execute(runExecutor, task)).resolves.toMatchObject({ success: true });
    expect(readFileSync(include)).toStrictEqual(readFileSync(join(client.root, 'Shade.txt')));
    expect(readFileSync(library)).not.toStrictEqual(bytes);
    expect(stamp(source)).toBe(digested);
});
