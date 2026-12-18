import { Buffer } from 'node:buffer';
import { buffer } from 'node:stream/consumers';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { readDeclarations } from '@rasm/extendscript/declarations';
import { Array, Cause, Effect, FileSystem, Match, Option, Path, PlatformError, Predicate, Ref, Sink, Stream, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAYLOAD = 'payloads/AdobeExtendScriptToolkit_4_LS22/AdobeExtendScriptToolkit_4_LS22.zip';
const DECLARATIONS = ['Assets2/xplat/CommonOMV/javascript.xml', 'Assets2/xplat/CommonOMV/scriptui.xml'] as const;
const HOST = `<dictionary><package>
<classdef name="Point" dynamic="true"><elements type="class"><property name="anchor"><datatype><type>Number</type><array/></datatype></property></elements></classdef>
<classdef name="Layer" dynamic="true"><elements type="instance"><property name="name"><datatype><type>String</type></datatype></property></elements></classdef>
<classdef name="BlendMode" enumeration="true"><elements type="class"><property name="MULTIPLY"><datatype><type>number</type><value>2</value></datatype></property></elements></classdef>
</package></dictionary>`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const commandLine = (command: Parameters<ChildProcessSpawner.ChildProcessSpawner['Service']['spawn']>[0]) => (command._tag === 'StandardCommand' ? [command.command, ...command.args.filter(Predicate.isString)] : []);
const exited = ChildProcessSpawner.makeHandle({
    pid: ChildProcessSpawner.ProcessId(1),
    exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(0)),
    exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }),
    isRunning: Effect.succeed(false),
    kill: () => Effect.void,
    stdin: Sink.drain,
    stdout: Stream.empty,
    stderr: Stream.empty,
    all: Stream.empty,
    getInputFd: () => Sink.drain,
    getOutputFd: () => Stream.empty,
    unref: Effect.succeed(Effect.void),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'merges distinct core dictionaries and the installed host; reads qualifiers, ranges, types, and inheritance',
    Effect.fnUntraced(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* fs.makeTempDirectoryScoped();
        const javascript = `<dictionary><package>
<classdef name="File" dynamic="true"><shortdesc>File handle</shortdesc><superclass>BaseFile</superclass>
    <elements type="constructor"><method name="File"><parameters><parameter name="path" optional="true"><datatype><type>String</type></datatype></parameter></parameters></method></elements>
    <elements type="class"><property name="separator" rwaccess="readonly"><datatype><type>String</type></datatype></property><method name="open"><datatype><type>File</type></datatype></method></elements>
    <elements type="instance">
        <property name="length" rwaccess="readonly"><datatype><type>Number</type><min>0</min><max>4096</max></datatype></property>
        <method name="write"><parameters><parameter name="text" optional="true"><datatype><type>String</type></datatype><datatype><type>Number</type><array size="4"/></datatype></parameter></parameters><datatype><type>Boolean</type></datatype></method>
    </elements>
</classdef>
<classdef name="Math" dynamic="true"><elements type="class"><property name="PI" rwaccess="readonly"><datatype><type>Number</type></datatype></property></elements></classdef>
<classdef name="Point" dynamic="true"><elements type="instance"><property name="left"><datatype><type>Number</type></datatype></property></elements></classdef>
<classdef name="Rectangle"><elements type="class"><property name="core"><datatype><type>Number</type></datatype></property></elements></classdef>
</package></dictionary>`;
        const scriptui = `<dictionary><package>
<classdef name="Window"><elements type="instance"><property name="text" rwaccess="readwrite"><datatype><type>String</type></datatype></property></elements></classdef>
<classdef name="Rectangle"><elements type="class"><property name="bounds"><datatype><type>Number</type><array/></datatype></property></elements></classdef>
</package></dictionary>`;
        yield* fs.writeFileString(path.join(folder, 'javascript.xml'), javascript);
        yield* fs.writeFileString(path.join(folder, 'scriptui.xml'), scriptui);
        const { definition, index } = yield* readDeclarations(HOST, folder).pipe(
            Effect.provideService(
                ChildProcessSpawner.ChildProcessSpawner,
                ChildProcessSpawner.make(() => Effect.die(new Error('cached declarations attach no image'))),
            ),
        );

        assert.deepStrictEqual(index, { _tag: 'Index', classes: ['File', 'Layer', 'Math', 'Point', 'Rectangle', 'Window'], enumerations: ['BlendMode'] });
        const file = yield* definition('File');
        assert(file._tag === 'Class');
        const { constructible, parents, fields, methods, description } = file;
        assert.deepStrictEqual({ constructible, parents, description }, { constructible: true, parents: ['BaseFile'], description: Option.some('File handle') });
        assert.deepStrictEqual(fields.map(Struct.pick(['name', 'type', 'static', 'readonly', 'minimum', 'maximum', 'optional'])), [
            { name: 'separator', type: Option.some('String'), static: true, readonly: true, minimum: Option.none(), maximum: Option.none(), optional: false },
            { name: 'length', type: Option.some('Number'), static: false, readonly: true, minimum: Option.some(0), maximum: Option.some(4096), optional: false },
        ]);
        assert.deepStrictEqual(
            methods.map(({ name, type, static: isStatic, parameters }) => ({ name, type, static: isStatic, parameters: parameters.map(Struct.pick(['name', 'type', 'optional'])) })),
            [
                { name: 'open', type: Option.some('File'), static: true, parameters: [] },
                { name: 'write', type: Option.some('Boolean'), static: false, parameters: [{ name: 'text', type: Option.some('String | Number[]'), optional: true }] },
            ],
        );

        const remaining = yield* Effect.forEach(['Math', 'Layer', 'Point', 'Rectangle', 'Window', 'BlendMode'], definition);
        assert.deepStrictEqual(
            remaining.map(
                Match.typeTags<(typeof remaining)[number], unknown>()({
                    Class: (declared) => ({ name: declared.name, constructible: declared.constructible, fields: declared.fields.map(Struct.pick(['name', 'type', 'readonly', 'static'])) }),
                    Enumeration: ({ name, members }) => ({ name, members: members.map(Struct.pick(['name', 'value'])) }),
                }),
            ),
            [
                { name: 'Math', constructible: false, fields: [{ name: 'PI', type: Option.some('Number'), readonly: true, static: true }] },
                { name: 'Layer', constructible: false, fields: [{ name: 'name', type: Option.some('String'), readonly: false, static: false }] },
                { name: 'Point', constructible: true, fields: [{ name: 'anchor', type: Option.some('Number[]'), readonly: false, static: false }] },
                { name: 'Rectangle', constructible: true, fields: [{ name: 'bounds', type: Option.some('Number[]'), readonly: false, static: false }] },
                { name: 'Window', constructible: false, fields: [{ name: 'text', type: Option.some('String'), readonly: false, static: false }] },
                { name: 'BlendMode', members: [{ name: 'MULTIPLY', value: Option.some('2') }] },
            ],
        );
    }, Effect.provide(layer)),
);

it.effect(
    'attaches the image when the cache lacks a declaration file, and fails with the error the attach raised',
    Effect.fnUntraced(function* () {
        const [fs, requested] = yield* Effect.all([FileSystem.FileSystem, Ref.make<readonly (readonly string[])[]>([])]);
        const folder = yield* fs.makeTempDirectoryScoped();
        const refused = PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' });
        const spawner = ChildProcessSpawner.make((command) => requested.pipe(Ref.update(Array.append(commandLine(command))), Effect.andThen(refused)));
        const failed = yield* readDeclarations(HOST, folder).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner), Effect.flip);
        assert.strictEqual(failed, refused);
        const commands = yield* Ref.get(requested);
        const attach = yield* Effect.fromOption(Array.head(commands));
        const mount = yield* Effect.fromOption(Array.get(attach, 5));
        assert.deepStrictEqual(commands, [['diskutil', 'image', 'attach', '--nobrowse', '--mountPoint', mount, 'https://raw.githubusercontent.com/Adobe-CEP/CEP-Resources/b748e7cc41f9e682da4cb4eb8b37b2eca2281486/ExtendScript-Toolkit/AdobeExtendScriptToolkit_4_LS22.dmg']]);
    }, Effect.provide(layer)),
);

it.effect(
    'reads each declaration file out of the payload archive of the image it attached, refuses one whose hash differs from the pinned one, and ejects the image',
    Effect.fnUntraced(function* () {
        const [fs, path, requested] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Ref.make<readonly (readonly string[])[]>([])]);
        const folder = yield* fs.makeTempDirectoryScoped();
        const entries = DECLARATIONS.map((member) => ZipEntry.createSync(member, Buffer.from('<dictionary/>')));
        const archive = yield* Effect.tryPromise({ try: () => buffer(createZipArchive(entries)), catch: (cause) => new Cause.UnknownError(cause, `${PAYLOAD} does not encode`) }).pipe(Effect.orDie);
        const spawner = ChildProcessSpawner.make((command) =>
            Effect.gen(function* () {
                const given = commandLine(command);
                yield* Ref.update(requested, Array.append(given));
                yield* (given[2] === 'attach' && given[4] === '--mountPoint' ? Array.get(given, 5) : Option.none<string>()).pipe(
                    Option.map(
                        Effect.fnUntraced(function* (at) {
                            const target = path.join(at, PAYLOAD);
                            yield* fs.makeDirectory(path.dirname(target), { recursive: true });
                            yield* fs.writeFile(target, archive);
                        }),
                    ),
                    Effect.transposeOption,
                );
                return exited;
            }),
        );
        const failed = yield* readDeclarations(HOST, folder).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner), Effect.flip);
        const commands = yield* Ref.get(requested);
        const attach = yield* Effect.fromOption(Array.head(commands));
        const mount = yield* Effect.fromOption(Array.get(attach, 5));
        assert.instanceOf(failed, PlatformError.PlatformError);
        assert.deepStrictEqual(
            [failed.reason._tag, failed.reason.description, commands, yield* fs.readDirectory(folder)],
            [
                'InvalidData',
                'Assets2/xplat/CommonOMV/javascript.xml hashes to sha256 e601f35a78e2601ef14a428f8185660da1890f5e7cdb5dccb08e0aa2c85f281f in place of fe1dbf4641b8caafe332915cdebf454e165c030d7529692629138a807596cab7',
                [
                    ['diskutil', 'image', 'attach', '--nobrowse', '--mountPoint', mount, 'https://raw.githubusercontent.com/Adobe-CEP/CEP-Resources/b748e7cc41f9e682da4cb4eb8b37b2eca2281486/ExtendScript-Toolkit/AdobeExtendScriptToolkit_4_LS22.dmg'],
                    ['diskutil', 'eject', mount],
                ],
                [],
            ],
        );
    }, Effect.provide(layer)),
);
