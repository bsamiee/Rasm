import { constants, cpSync, existsSync, globSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import { Array, Formatter, Option, Record, Schema } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/xcode-workspace';

// --- [VALUES] --------------------------------------------------------------------------

const checkout = resolve(import.meta.dirname, '../../../..');
const examples = join(checkout, 'tests/support/swift/PackageClients');

const inputs = [
    '.config/cmake',
    '.config/metal-textures',
    '.config/metal.cfg',
    '.config/xcode/xcode.xcconfig',
    'libs/cpp',
    'libs/swift',
    'libs/typescript/adobe/platform/uxp/mark.svg',
    'products/apps/adobe/atelier',
    'products/macos/rasad',
    'products/macos/relay',
    'tests/libs/swift',
    'tests/libs/typescript/macos/automation/server-messages.json',
    'tests/products/macos/relay',
    'tests/support/swift/Fixtures',
    'tests/support/swift/TestSupport',
    'tests/support/swift/TestSupportTests',
];

const omitted = new Set(['.build', '.cache', '.git', '.swiftpm', 'dist', 'node_modules', 'package.json', 'Package.resolved', 'Package.swift', 'project.json']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const metalPlan = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ configurations: Schema.Array(Schema.Unknown), defaultOptions: Schema.Unknown, version: Schema.Int })));
const resolution = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ pins: Schema.Array(Schema.JsonObject), version: Schema.Int })));

const copy = (from: string, to: string) => cpSync(from, to, { recursive: true, verbatimSymlinks: true, mode: constants.COPYFILE_FICLONE, filter: (path) => !omitted.has(basename(path)) && !['.xcworkspace', '.xcodeproj'].includes(extname(path)) });

const materialize = (root: string) => {
    inputs.forEach((file) => copy(join(checkout, file), join(root, file)));
    const cpp = join(root, 'libs/cpp');
    globSync('**/module.modulemap', { cwd: cpp })
        .map((map) => dirname(map))
        .filter((directory) => existsSync(join(cpp, directory, 'CMakeLists.txt')))
        .forEach((directory) => writeFileSync(join(cpp, directory, 'project.json'), `${Formatter.formatJson({ name: `native-${directory.replaceAll('/', '-')}` })}\n`));
    globSync('.cache/listing-tools', { cwd: checkout }).forEach((path) => {
        const destination = join(root, path);
        mkdirSync(dirname(destination), { recursive: true });
        symlinkSync(realpathSync(join(checkout, path)), destination);
    });
    return readFileSync(join(checkout, 'Package.swift'), 'utf-8');
};

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend('client', ({ workspace, scheme }) => {
    const folder = 'Package clients';
    const client = join(folder, 'Client');
    const tools = join(folder, 'Tools.git');
    const root = join(workspace.root, client);
    const provider = join(workspace.root, tools);
    const cache = join(workspace.root, '.cache');
    const home = join(cache, 'home');
    mkdirSync(home, { recursive: true });
    vi.stubEnv('HOME', home).stubEnv('CFFIXED_USER_HOME', home).stubEnv('XDG_CACHE_HOME', cache).stubEnv('METAL_AIR_CACHE_DIR', cache);
    workspace.write({ '.gitignore': '.cache/\ndist/\n' });

    const stage = ({ headers = 'NativeHeaders', rendering = true, local = false }: { readonly headers?: 'NativeHeaders' | 'Color' | 'Rendering'; readonly rendering?: boolean; readonly local?: boolean } = {}) => {
        const source = materialize(provider);
        const files = rendering ? ['Sources/*', 'Tests', 'Plugins', 'Shade.txt'] : ['Sources/{CoatLayout,Coatings,Surface,MeshDigest,PackageReader}'];
        globSync(files, { cwd: examples }).forEach((file) => copy(join(examples, file), join(local && ['Sources/CoatLayout', 'Sources/Coatings'].includes(file) ? provider : root, file)));
        globSync('Sources/**/*.in', { cwd: root }).forEach((file) => renameSync(join(root, file), join(root, dirname(file), basename(file, '.in'))));
        const layout = join(root, 'Sources/CoatLayout');
        const headersToMove = !rendering && !local ? globSync(['module.modulemap', 'studio/*.h'], { cwd: layout }) : [];
        headersToMove.forEach((file) => {
            const destination = join(layout, 'include', file);
            mkdirSync(dirname(destination), { recursive: true });
            renameSync(join(layout, file), destination);
        });
        const values = { CHECKOUT: relative(root, provider), HEADERS: headers, RENDERING: rendering, LOCAL: local };
        const render = (template: string) => Record.toEntries(values).reduce((body, [name, value]) => body.replaceAll(`@${name}@`, String(value)), readFileSync(join(examples, template), 'utf-8'));
        workspace.write({ [join(client, 'Package.resolved')]: Formatter.formatJson(resolution(readFileSync(join(checkout, 'Package.resolved'), 'utf-8'))), [join(client, 'Package.swift')]: render('Package.swift.in'), [join(tools, 'Package.swift')]: `${source}\n${render('Local.swift.in')}` });
    };

    const hosted = () => {
        const container = join(folder, 'Halo.xcworkspace');
        const plan = Option.getOrThrow(Array.head(globSync('.config/xcode/*-Metal.xctestplan', { cwd: checkout })));
        const target = { containerPath: `container:${basename(root)}`, identifier: 'HaloMetalTests', name: 'HaloMetalTests' };
        workspace.write({ ...scheme(container, 'Halo', { folder: basename(root), builds: ['Halos'], plans: ['Metal'] }), [join(folder, 'Metal.xctestplan')]: Formatter.formatJson({ ...metalPlan(readFileSync(join(checkout, plan), 'utf-8')), testTargets: [{ target }] }) });
        const resolved = join(workspace.root, container, 'xcshareddata/swiftpm/Package.resolved');
        mkdirSync(dirname(resolved), { recursive: true });
        symlinkSync(relative(dirname(resolved), join(root, 'Package.resolved')), resolved);
    };

    const output = (commands: readonly (readonly string[])[], flag: string) => {
        const path = Array.findFirst(commands, (command) => Array.findFirst(command, (_, index) => command[index - 1] === flag));
        return resolve(workspace.root, Option.getOrThrow(path));
    };

    const shaders = (cwd: string, build: () => Promise<{ readonly success: boolean }>) => {
        const files = globSync('**/Halos/**/{ShaderInterface.swift,Shade.inc}', { cwd });
        const find = (file: string) => join(cwd, Option.getOrThrow(Array.findFirst(files, (path) => basename(path) === file)));
        const source = find('ShaderInterface.swift');
        const library = join(dirname(source), 'default.metallib');
        const include = find('Shade.inc');
        const producer = join(root, 'Shade.txt');
        const outputs = { source, library };
        const bytes = Record.map(outputs, (file) => readFileSync(file));
        const stamp = (file: string) => statSync(file, { bigint: true }).mtimeNs;
        const objects = () => Record.fromEntries(globSync('metal-air/libraries/*/*.air', { cwd: cache }).map((file) => [file, stamp(join(cache, file))] as const));
        const rebuild = () => expect(build()).resolves.toMatchObject({ success: true });
        expect(bytes.source.toString()).toMatch(/shaderInterfaceDigest.*0x[\da-f]{16}/v);
        expect(bytes.library.byteLength).toBeGreaterThan(0);
        expect(readFileSync(include)).toStrictEqual(readFileSync(producer));

        return {
            async unchanged() {
                const before = Record.map(outputs, stamp);
                writeFileSync(join(dirname(include), 'Stale.inc'), '#error stale sibling\n');
                await rebuild();
                expect(Record.map(outputs, stamp)).toStrictEqual(before);
            },
            async restore(file: 'library' | 'source') {
                const kept = file === 'library' ? source : library;
                const before = stamp(kept);
                rmSync(outputs[file]);
                await rebuild();
                expect(readFileSync(outputs[file])).toStrictEqual(bytes[file]);
                expect(stamp(kept)).toBe(before);
            },
            async revise() {
                const digest = stamp(source);
                const previous = objects();
                writeFileSync(producer, '#error interrupted shader build\n');
                await expect(build()).rejects.toThrow(/swift build .*exited/v);
                expect(objects()).toStrictEqual(previous);
                expect(readFileSync(library)).toStrictEqual(bytes.library);

                writeFileSync(producer, 'constant float radiusScale = 0.9F;\n');
                await rebuild();
                const current = objects();
                expect(current).toMatchObject(previous);
                expect(Record.size(current)).toBe(Record.size(previous) + 1);
                expect(readFileSync(include)).toStrictEqual(readFileSync(producer));
                expect(readFileSync(library)).not.toStrictEqual(bytes.library);
                expect(stamp(source)).toBe(digest);
            },
        };
    };

    return { client, root, provider, stage, hosted, output, shaders };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
