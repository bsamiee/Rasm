import { appendFileSync, globSync } from 'node:fs';
import { basename, join } from 'node:path';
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
const parameters = ['grain', 'grain.size', 'tint'];

const test = it.extend('build', ({ client, workspace }) => async () => {
    const graph = await workspace.graph(swiftPlugin);
    const project = Option.getOrThrow(Array.findFirst(Record.values(graph.nodes), (node) => node.data.root === client.client && node.data.targets?.['build'] !== undefined));
    const task = { graph, project: project.name, target: 'build', configuration: 'debug' };
    const { commands } = await workspace.targetOptions(runExecutor.options, task);
    const scratch = client.output(commands, '--scratch-path');

    await workspace.execute(runExecutor, task);

    return {
        task,
        scratch,
        read: async () => {
            const { text } = await workspace.run(join(SwiftPackage.binPath(scratch, 'Debug'), 'PackageReader'), [], { cwd: client.root });
            return decodeObject(text);
        },
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { route: 'its own package and headers of the color library', selection: { rendering: false, headers: 'Color' } },
    { route: 'the package of its tools', selection: { rendering: false, local: true } },
] as const)('a client without the renderer reads a native module and its presets from $route', { timeout }, async ({ selection }, { client, build }) => {
    client.stage(selection);

    const { read } = await build();
    const reading = await read();

    expect(reading).toMatchObject(surface);
    expect(decodeRows(reading['listing']).map((row) => row['path'])).toStrictEqual(parameters);
});

test('an outside Swift package builds a native import, preset, interface digest and shader from this checkout', { timeout }, async ({ client, workspace, build }) => {
    client.stage();
    const { task, scratch, read } = await build();
    const reading = await read();

    const near = (value: number): unknown => expect.closeTo(value, 7);

    expect(reading).toMatchObject({
        ...surface,
        parameters,
        mesh: 72,
        reach: 8,
        glyphSize: 120,
        glyphAlignment: 4,
        outline: 80,
        grain: { name: 'grain.size', unit: 'mm', limits: [0, near(0.01)], usual: [near(0.0001), near(0.001)] },
        aggregate: false,
        millimeters: [near(0.5), near(0.75)],
        duration: { name: 'longest', unit: 's', limits: [0, 1], usual: [near(0.004), near(0.1)] },
        seconds: false,
        held: [0, 0.5, 1],
        refusals: [{ place: 'scheduling_commands.longest', value: 1.25 }],
        distance: [1.5, 10],
        camera: [-0.27, -0.75, 0.6, 0, 0, 0, 2.5, 1],
        preservedView: true,
        computed: { place: 'diameter', reason: 'absent' },
        preservedHalo: true,
        preservedImageHalo: true,
        openedWithoutCatalog: false,
    });

    const design = { effects: [{ effect: 'halo', radius: 7.5, color: 'black' }] };

    expect(decodeObject(reading['design'])).toStrictEqual(design);
    expect(decodeObject(reading['unregistered'])).toStrictEqual(design);
    expect(reading['meshes']).toMatch(/^[\da-f]{1,16}$/v);
    expect(reading['denoising']).toMatch(/^[\da-f]{1,16}$/v);
    expect(reading['selected']).toStrictEqual([reading['meshes'], reading['denoising']]);

    const plugins = join(scratch, 'plugins/outputs');
    const interfaces = (target: string) =>
        globSync(`**/${target}/**/*Interface.swift`, { cwd: plugins })
            .map((file) => basename(file))
            .toSorted();

    expect(interfaces('MeshDigest')).toStrictEqual(['MeshesInterface.swift']);
    expect(interfaces('SurfaceDigest')).toStrictEqual(['DenoisingInterface.swift']);
    expect(interfaces('SurfaceDigests')).toStrictEqual(['DenoisingInterface.swift', 'MeshesInterface.swift']);

    const shaders = client.shaders(plugins, () => workspace.execute(runExecutor, task));
    appendFileSync(join(client.provider, 'libs/cpp/geometry/meshes/body.h'), '\n');
    await shaders.unchanged();
    const revised = await read();

    expect(revised['meshes']).not.toBe(reading['meshes']);
    expect(revised['selected']).toStrictEqual([revised['meshes'], reading['denoising']]);

    await shaders.restore('library');
    await shaders.restore('source');
    await shaders.revise();
});
