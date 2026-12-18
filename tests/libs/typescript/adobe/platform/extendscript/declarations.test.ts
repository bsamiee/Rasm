import { Buffer } from 'node:buffer';
import { buffer } from 'node:stream/consumers';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { readDeclarations } from '@rasm/extendscript/declarations';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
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

const CORE = {
    'javascript.xml': `<dictionary><package>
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
</package></dictionary>`,
    'scriptui.xml': `<dictionary><package>
<classdef name="Window"><elements type="instance"><property name="text" rwaccess="readwrite"><datatype><type>String</type></datatype></property></elements></classdef>
<classdef name="Rectangle"><elements type="class"><property name="bounds"><datatype><type>Number</type><array/></datatype></property></elements></classdef>
</package></dictionary>`,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const cached = Effect.fnUntraced(function* () {
    const folder = yield* temporaryFolder(CORE);
    return yield* readDeclarations(HOST, folder).pipe(
        Effect.provideService(
            ChildProcessSpawner.ChildProcessSpawner,
            ChildProcessSpawner.make(() => Effect.die(new Error('cached declarations attach no image'))),
        ),
    );
});
const recording = (requested: Ref.Ref<readonly (readonly string[])[]>, answer: (given: readonly string[]) => Effect.Effect<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError>) =>
    ChildProcessSpawner.make((command) => Ref.update(requested, Array.append(commandLine(command))).pipe(Effect.andThen(answer(commandLine(command)))));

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

it.layer(layer)('readDeclarations', (suite) => {
    suite.effect(
        'indexes the classes and enumerations of every core dictionary and the host once, a later dictionary replacing a class of the same name',
        Effect.fnUntraced(function* () {
            const { definition, index } = yield* cached();
            assert.deepStrictEqual(index, { _tag: 'Index', classes: ['File', 'Layer', 'Math', 'Point', 'Rectangle', 'Window'], enumerations: ['BlendMode'] });
            const replaced = yield* Effect.forEach(['Point', 'Rectangle'], definition);
            assert.deepStrictEqual(
                replaced.map((declared) => (declared._tag === 'Class' ? declared.fields.map(({ name }) => name) : [])),
                [['anchor'], ['bounds']],
            );
        }),
    );

    suite.effect(
        'reads access, range, optional parameters, union and array types, static members and inheritance of a class',
        Effect.fnUntraced(function* () {
            const { definition } = yield* cached();
            const file = yield* definition('File');
            assert(file._tag === 'Class');
            assert.deepStrictEqual([file.constructible, file.parents, file.description], [true, ['BaseFile'], Option.some('File handle')]);
            assert.deepStrictEqual(file.fields.map(Struct.pick(['name', 'type', 'static', 'readonly', 'minimum', 'maximum', 'optional'])), [
                { name: 'separator', type: Option.some('String'), static: true, readonly: true, minimum: Option.none(), maximum: Option.none(), optional: false },
                { name: 'length', type: Option.some('Number'), static: false, readonly: true, minimum: Option.some(0), maximum: Option.some(4096), optional: false },
            ]);
            assert.deepStrictEqual(
                file.methods.map(({ name, type, static: isStatic, parameters }) => ({ name, type, static: isStatic, parameters: parameters.map(Struct.pick(['name', 'type', 'optional'])) })),
                [
                    { name: 'open', type: Option.some('File'), static: true, parameters: [] },
                    { name: 'write', type: Option.some('Boolean'), static: false, parameters: [{ name: 'text', type: Option.some('String | Number[]'), optional: true }] },
                ],
            );
        }),
    );

    suite.effect(
        'reads a class holding only static members or only instance members as not constructible, and an enumeration with its member values',
        Effect.fnUntraced(function* () {
            const { definition } = yield* cached();
            const declared = yield* Effect.forEach(['Math', 'Layer', 'Window', 'BlendMode'], definition);
            assert.deepStrictEqual(declared.map(Match.typeTags<(typeof declared)[number], unknown>()({ Class: ({ constructible }) => constructible, Enumeration: ({ members }) => members.map(Struct.pick(['name', 'value'])) })), [false, false, false, [{ name: 'MULTIPLY', value: Option.some('2') }]]);
        }),
    );

    suite.effect(
        'attaches the image once when the cache lacks a declaration file, and fails with the error the attach raised',
        Effect.fnUntraced(function* () {
            const [fs, requested] = yield* Effect.all([FileSystem.FileSystem, Ref.make<readonly (readonly string[])[]>([])]);
            const refused = PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' });
            const failed = yield* readDeclarations(HOST, yield* fs.makeTempDirectoryScoped()).pipe(
                Effect.provideService(
                    ChildProcessSpawner.ChildProcessSpawner,
                    recording(requested, () => Effect.fail(refused)),
                ),
                Effect.flip,
            );
            assert.strictEqual(failed, refused);
            assert.lengthOf(yield* Ref.get(requested), 1);
        }),
    );

    suite.effect(
        'refuses a payload declaration whose hash differs from the pinned one, caches nothing, and ejects the image it attached',
        Effect.fnUntraced(function* () {
            const [fs, path, requested] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Ref.make<readonly (readonly string[])[]>([])]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const archive = yield* Effect.tryPromise({ try: () => buffer(createZipArchive(DECLARATIONS.map((member) => ZipEntry.createSync(member, Buffer.from('<dictionary/>'))))), catch: (cause) => new Cause.UnknownError(cause, `${PAYLOAD} does not encode`) }).pipe(Effect.orDie);
            const mounted = (given: readonly string[]) => (given.includes('attach') ? Array.get(given, given.indexOf('--mountPoint') + 1) : Option.none<string>());
            const spawner = recording(requested, (given) =>
                Option.match(mounted(given), {
                    onNone: () => Effect.succeed(exited),
                    onSome: (at) => {
                        const target = path.join(at, PAYLOAD);
                        return fs.makeDirectory(path.dirname(target), { recursive: true }).pipe(Effect.andThen(fs.writeFile(target, archive)), Effect.as(exited));
                    },
                }),
            );
            const failed = yield* readDeclarations(HOST, folder).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner), Effect.flip);
            const commands = yield* Ref.get(requested);
            const mount = yield* Effect.fromOption(Array.findFirst(commands, (given) => Option.isSome(mounted(given))).pipe(Option.flatMap(mounted)));
            assert.instanceOf(failed, PlatformError.PlatformError);
            assert.strictEqual(failed.reason._tag, 'InvalidData');
            assert.deepStrictEqual(Array.last(commands), Option.some(['diskutil', 'eject', mount]));
            assert.isEmpty(yield* fs.readDirectory(folder));
        }),
    );
});
