import { Buffer } from 'node:buffer';
import { buffer } from 'node:stream/consumers';
import { runInNewContext } from 'node:vm';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { readDeclarations } from '@rasm/extendscript/declarations';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { ObjectModelError } from '@rasm/object-model/errors';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { parse } from 'acorn';
import { Array, Cause, Effect, FileSystem, Formatter, Match, Option, Path, PlatformError, Predicate, Ref, Schema, Sink, Stream, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type Expression = string | { readonly op: '||' | '&&'; readonly left: Expression; readonly right: Expression } | { readonly test: Expression; readonly consequent: Expression; readonly alternate: Expression };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ES3 = { ecmaVersion: 3, allowReserved: 'never', preserveParens: true } as const;
const BOUND = { a: 'ink', b: 'paper', c: 'bleed', d: 'slug' } as const;
const BINDINGS = Struct.keys(BOUND).reduce<readonly Readonly<Record<string, 0 | string>>[]>(
    (rows, key) =>
        rows.flatMap((row) => [
            { ...row, [key]: 0 },
            { ...row, [key]: BOUND[key] },
        ]),
    [{}],
);
const MODERN = [
    { named: 'optional chaining and nullish defaults', code: 'const width = (frame) => frame?.bounds?.[2] ?? 7; [width({ bounds: [1, 2, 0] }), width(null)].join(",");', expected: '0,7' },
    { named: 'arrow functions and template text', code: 'const label = (page) => `page ${page.name}`; label({name: "A"});', expected: 'page A' },
    { named: 'destructuring and spread', code: 'const { name, ...rest } = {name: "Ink", items: ["Paper", "Bleed"]}; [...rest.items, name].join(",");', expected: 'Paper,Bleed,Ink' },
    { named: 'classes and methods', code: 'class Swatch { constructor(name) { this.name = name; } label() { return "swatch " + this.name; } } new Swatch("Magenta").label();', expected: 'swatch Magenta' },
    { named: 'for-of loops and block bindings', code: 'let sum = 0; for (const item of [1, 4, 8]) { let seen = item * 2; sum += seen; } sum;', expected: 26 },
    { named: 'reserved words as member names', code: 'const preferences = {default: {delete: (a,b) => a-b}}; const style = {class: 12, new: 5}; preferences.default.delete(style.class, style.new);', expected: 7 },
    { named: 'reserved member name after comment holding dot', code: 'const preset = {default: "high"}; preset./* from a.b */default;', expected: 'high' },
    { named: 'reserved words as property keys', code: 'var row = { default: 1, new: 2, in: 3 }; row.default + 10 * row.new + 100 * row.in;', expected: 321 },
    { named: 'reserved words ending a grouped operand', code: 'var override = false, preset = {default: "print"}; override || preset && preset.default;', expected: 'print' },
    { named: 'exponents', code: 'var side = 7; side ** 2;', expected: 49 },
] as const;
const PAYLOAD = 'payloads/AdobeExtendScriptToolkit_4_LS22/AdobeExtendScriptToolkit_4_LS22.zip';
const DECLARATIONS = ['Assets2/xplat/CommonOMV/javascript.xml', 'Assets2/xplat/CommonOMV/scriptui.xml'] as const;
const HOST = `<dictionary><package>
<classdef name="Point" dynamic="true"><elements type="class"><property name="anchor"><datatype><type>Number</type><array/></datatype></property></elements></classdef>
<classdef name="Layer" dynamic="true"><elements type="instance"><property name="name"><datatype><type>String</type></datatype></property></elements></classdef>
<classdef name="BlendMode" enumeration="true"><elements type="class"><property name="MULTIPLY"><datatype><type>number</type><value>2</value></datatype></property></elements></classdef>
</package></dictionary>`;

// --- [MODELS] --------------------------------------------------------------------------

const Expression: Schema.Codec<Expression> = Schema.Union([
    Schema.Literals(['a', 'b', 'c', 'd']),
    Schema.Struct({ op: Schema.Literals(['||', '&&']), left: Schema.suspend(() => Expression), right: Schema.suspend(() => Expression) }),
    Schema.Struct({ test: Schema.suspend(() => Expression), consequent: Schema.suspend(() => Expression), alternate: Schema.suspend(() => Expression) }),
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const rank = Match.type<Expression>().pipe(
    Match.when(Predicate.isString, () => 4),
    Match.when({ test: Match.any }, () => 1),
    Match.when({ op: '||' }, () => 2),
    Match.orElse(() => 3),
);
const wrapped = (child: Expression, least: number): string => (rank(child) >= least ? printed(child) : `(${printed(child)})`);
const printed: (expression: Expression) => string = Match.type<Expression>().pipe(
    Match.when(Predicate.isString, (name) => name),
    Match.when({ test: Match.any }, ({ test, consequent, alternate }) => `${wrapped(test, 2)} ? ${wrapped(consequent, 1)} : ${wrapped(alternate, 1)}`),
    Match.when({ op: Match.any }, (logical) => `${wrapped(logical.left, rank(logical))} ${logical.op} ${wrapped(logical.right, rank(logical) + 1)}`),
    Match.exhaustive,
);
const evaluated = (code: string) => Array.map(BINDINGS, (bound): unknown => runInNewContext(`var x;\n${code}\nx;`, { ...bound }));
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

describe(ExtendScript.lower, () => {
    it.effect.each(MODERN)(
        'lowers $named to an executable strict ES3 script',
        Effect.fnUntraced(function* ({ code, expected }) {
            const { code: lowered } = yield* ExtendScript.lower(code, 'body.js');
            yield* Effect.try({ try: () => parse(lowered, ES3), catch: (cause) => new Cause.UnknownError(cause, lowered) });
            assert.strictEqual((yield* UxpHostFixture.runVm(code)).result, expected);
            assert.strictEqual((yield* UxpHostFixture.runVm(lowered, { es5: true })).result, expected);
        }),
    );

    it.effect.each([
        { named: '&& right of ||', code: 'x = a || b && c;', grouped: 'x = a || (b && c);\n' },
        { named: 'ternary in alternate of ternary', code: 'x = a ? b : c ? d : e;', grouped: 'x = a ? b : (c ? d : e);\n' },
        { named: 'ternary in consequent of ternary', code: 'x = a ? b ? c : d : e;', grouped: 'x = a ? (b ? c : d) : e;\n' },
    ])(
        'parenthesizes $named',
        Effect.fnUntraced(function* ({ code, grouped }) {
            assert.strictEqual((yield* ExtendScript.lower(code, 'body.js')).code, grouped);
        }),
    );

    it.effect.prop(
        'keeps what every || && ?: expression evaluates to',
        { expression: Expression },
        Effect.fnUntraced(function* ({ expression }) {
            const source = `x = ${printed(expression)};`;
            const { code } = yield* ExtendScript.lower(source, 'body.js');
            assert.deepStrictEqual(evaluated(code), evaluated(source));
        }),
        { arbitrary: { seed: 2026 } },
    );

    it.effect(
        'keeps modern syntax and skips ExtendScript-specific grouping for an explicitly supplied target',
        Effect.fnUntraced(function* () {
            const code = 'const preset = { default: "paper" }; const ink = null ?? preset.default; ink || true && false;';
            const { code: modern } = yield* ExtendScript.lower(code, 'target.js', { targets: { chrome: '120' } });
            assert.include(modern, 'const preset');
            assert.include(modern, 'preset.default');
            assert.include(modern, 'ink || true && false');
            assert.strictEqual((yield* UxpHostFixture.runVm(modern)).result, 'paper');
        }),
    );

    it.effect(
        'reports the SWC syntax diagnostic at the source line',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(ExtendScript.lower('var good = 1;\nvar other = good;\nvar broken = ;', 'syntax.js'));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual(failed.reason, { _tag: 'Thrown', line: Option.some(3) });
            assert.include(failed.subject, 'Expression expected');
        }),
    );

    it.effect(
        'maps a lowered line back to the TypeScript line it came from, and a line past the lowered code to none',
        Effect.fnUntraced(function* () {
            const { code, origin } = yield* ExtendScript.lower("const first: number = 1; const second = first + 1;\nthrow new Error('marked ' + second);", 'body.ts');
            const line = code.slice(0, code.indexOf('marked')).split('\n').length;
            assert.notStrictEqual(line, 2);
            assert.deepStrictEqual([origin(line), origin(code.split('\n').length + 1)], [Option.some(2), Option.none()]);
        }),
    );
});

describe(bundleScript, () => {
    it.effect(
        'builds the host script as a strict ES3 script whose writer answers JSON',
        Effect.fnUntraced(function* () {
            const script = yield* Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) });
            yield* Effect.try({ try: () => parse(script, ES3), catch: (cause) => new Cause.UnknownError(cause, script) });
            assert.strictEqual(runInNewContext(`${script}\nhost.ExtendScriptHost.reply(function () { return { ink: [1, "two"] }; });`), '{"_tag":"Value","value":{"ink":[1,"two"]}}');
        }),
    );

    it.effect(
        'bundles an unnamed side-effecting entry through the filtered virtual wrapper into strict ES3',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const entry = path.join(folder, 'effect.ts');
            yield* fs.writeFileString(entry, 'const label = "ready";\n(globalThis as Record<string, unknown>)["seen"] = label;\n');
            const script = yield* Effect.tryPromise({ try: () => bundleScript.call({ id: path.join(folder, 'caller.ts') }, './effect.ts'), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) });
            yield* Effect.try({ try: () => parse(script, ES3), catch: (cause) => new Cause.UnknownError(cause, script) });
            const sandbox: { seen?: string; globalThis?: unknown } = {};
            sandbox.globalThis = sandbox;
            runInNewContext(script, sandbox);
            assert.strictEqual(sandbox.seen, 'ready');
        }, Effect.provide(layer)),
    );
});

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
        const { definition, index } = yield* readDeclarations(HOST, folder);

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
        const archive = yield* Effect.tryPromise({
            try: () => buffer(createZipArchive(entries)),
            catch: (cause) => new Cause.UnknownError(cause, `${PAYLOAD} does not encode`),
        }).pipe(Effect.orDie);
        const spawner = ChildProcessSpawner.make((command) =>
            Effect.gen(function* () {
                const given = commandLine(command);
                yield* Ref.update(requested, Array.append(given));
                yield* Option.filter(Array.get(given, 5), () => given[2] === 'attach' && given[4] === '--mountPoint').pipe(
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
