import { Buffer } from 'node:buffer';
import { buffer } from 'node:stream/consumers';
import { runInNewContext } from 'node:vm';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { readDeclarations } from '@rasm/extendscript/declarations';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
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
    { named: 'optional chaining and nullish defaults', code: 'var width = frame?.bounds?.[2] ?? 0;' },
    { named: 'arrow functions and template text', code: `const label = (page) => \`page \${page.name}\`;` },
    { named: 'destructuring and spread', code: 'const { name, ...rest } = layer; const all = [...rest.items, name];' },
    { named: 'classes and methods', code: 'class Swatch { constructor(name) { this.name = name; } get label() { return this.name; } }' },
    { named: 'for-of loops and block bindings', code: 'for (const item of items) { let seen = item; }' },
    { named: 'reserved words as member names', code: 'preferences.default.delete(style.class, style.new);' },
    { named: 'a reserved member name after a comment holding a dot', code: 'var mode = preset./* from a.b */default;' },
    { named: 'reserved words as property keys', code: 'var row = { default: 1, new: 2, in: 3 };' },
    { named: 'reserved words ending a grouped operand', code: 'var mode = override || preset && preset.default;' },
    { named: 'exponents', code: 'var area = side ** 2;' },
] as const;
const PAYLOAD = 'payloads/AdobeExtendScriptToolkit_4_LS22/AdobeExtendScriptToolkit_4_LS22.zip';
const DECLARATIONS = ['Assets2/xplat/CommonOMV/javascript.xml', 'Assets2/xplat/CommonOMV/scriptui.xml'] as const;
const CORE = `<dictionary><package>
<classdef name="File" dynamic="true">
    <elements type="constructor"><method name="File"><parameters><parameter name="path" optional="true"><datatype><type>String</type></datatype></parameter></parameters></method></elements>
    <elements type="instance">
        <property name="length" rwaccess="readonly"><datatype><type>Number</type></datatype></property>
        <method name="write"><parameters><parameter name="text"><datatype><type>String</type></datatype><datatype><type>Number</type><array size="4"/></datatype></parameter></parameters><datatype><type>Boolean</type></datatype></method>
    </elements>
</classdef>
<classdef name="Math" dynamic="true"><elements type="class"><property name="PI" rwaccess="readonly"><datatype><type>Number</type></datatype></property></elements></classdef>
<classdef name="Point" dynamic="true"><elements type="instance"><property name="left"><datatype><type>Number</type></datatype></property></elements></classdef>
</package></dictionary>`;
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
const mounting = (requested: Ref.Ref<readonly string[]>, mount: (at: string) => Effect.Effect<void, PlatformError.PlatformError>) =>
    ChildProcessSpawner.make((command) =>
        Effect.gen(function* () {
            const given = commandLine(command);
            yield* Ref.update(requested, Array.append(given.join(' ')));
            yield* Option.filter(Array.get(given, given.indexOf('--mountPoint') + 1), () => given.includes('attach')).pipe(Option.map(mount), Effect.transposeOption);
            return exited;
        }),
    );
const unspawned = (requested: Ref.Ref<readonly string[]>, refused: PlatformError.PlatformError) => ChildProcessSpawner.make((command) => requested.pipe(Ref.update(Array.append(commandLine(command).join(' '))), Effect.andThen(refused)));
const readDefinition = Effect.fnUntraced(function* (name: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    yield* Effect.forEach(['javascript.xml', 'scriptui.xml'], (file) => fs.writeFileString(path.join(folder, file), CORE), { discard: true });
    const { definition } = yield* readDeclarations(HOST, folder);
    const found = yield* definition(name);
    return found._tag === 'Class'
        ? { constructible: found.constructible, fields: Array.map(found.fields, Struct.get('name')), methods: Array.map(found.methods, ({ name: method, parameters }) => [method, ...Array.map(parameters, ({ type }) => Option.getOrUndefined(type))]) }
        : { members: Array.map(found.members, ({ name: member, value }) => [member, Option.getOrUndefined(value)]) };
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ExtendScript.lower, () => {
    it.effect.each(MODERN)(
        'lowers $named to a script a strict ES3 parser reads',
        Effect.fnUntraced(function* ({ code }) {
            const { code: lowered } = yield* ExtendScript.lower(code, 'body.js');
            yield* Effect.try({ try: () => parse(lowered, ES3), catch: (cause) => new Cause.UnknownError(cause, lowered) });
        }),
    );

    it.effect.each([
        { named: 'an && right of ||', code: 'x = a || b && c;', grouped: 'x = a || (b && c);\n' },
        { named: 'a ternary in the alternate of a ternary', code: 'x = a ? b : c ? d : e;', grouped: 'x = a ? b : (c ? d : e);\n' },
        { named: 'a ternary in the consequent of a ternary', code: 'x = a ? b ? c : d : e;', grouped: 'x = a ? (b ? c : d) : e;\n' },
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
            const script = yield* Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host', 'host'), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) });
            yield* Effect.try({ try: () => parse(script, ES3), catch: (cause) => new Cause.UnknownError(cause, script) });
            assert.strictEqual(runInNewContext(`${script}\nhost.ExtendScriptHost.reply(function () { return { ink: [1, "two"] }; });`), '{"_tag":"Value","value":{"ink":[1,"two"]}}');
        }),
    );

    it.effect(
        'bundles an unnamed side-effecting entry through the filtered virtual wrapper into strict ES3',
        Effect.fnUntraced(
            function* () {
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
            },
            Effect.scoped,
            Effect.provide(layer),
        ),
    );
});

it.layer(layer)('ExtendScript object model', (methods) => {
    methods.effect.each([
        { behavior: 'reads a class with a constructor group as constructible, keeps its constructor out of its methods, and joins the datatypes a parameter states', name: 'File', definition: { constructible: true, fields: ['length'], methods: [['write', 'String | Number[]']] } },
        { behavior: 'reads a class without a constructor group as not constructible in a file stating constructors', name: 'Math', definition: { constructible: false, fields: ['PI'], methods: [] } },
        { behavior: 'reads a class with an instance group as not constructible in a file stating no constructor', name: 'Layer', definition: { constructible: false, fields: ['name'], methods: [] } },
        { behavior: 'takes a class the core and the installed dictionary both declare from the installed one, constructible there for lacking an instance group', name: 'Point', definition: { constructible: true, fields: ['anchor'], methods: [] } },
        { behavior: 'reads an enumeration with each member and its value', name: 'BlendMode', definition: { members: [['MULTIPLY', '2']] } },
    ] as const)('$behavior', ({ name, definition }) => Effect.map(readDefinition(name), (found) => assert.deepStrictEqual<unknown>(found, definition)));

    methods.effect(
        'attaches the image when the cache lacks a declaration file, and fails with the error the attach raised',
        Effect.fnUntraced(function* () {
            const [fs, requested] = yield* Effect.all([FileSystem.FileSystem, Ref.make<readonly string[]>([])]);
            const [folder, refused] = [yield* fs.makeTempDirectoryScoped(), PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' })];
            const failed = yield* readDeclarations(HOST, folder).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, unspawned(requested, refused)), Effect.flip);
            assert.deepStrictEqual([failed, Array.map(yield* Ref.get(requested), (argv) => argv.endsWith('.dmg'))], [refused, [true]]);
        }, Effect.scoped),
    );

    methods.effect(
        'reads each declaration file out of the payload archive of the image it attached, refuses one whose hash differs from the pinned one, and ejects the image',
        Effect.fnUntraced(function* () {
            const [fs, path, requested] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Ref.make<readonly string[]>([])]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const entries = DECLARATIONS.map((member) => ZipEntry.createSync(member, Buffer.from('<dictionary/>')));
            const archive = yield* Effect.tryPromise({
                try: () => buffer(createZipArchive(entries)),
                catch: (cause) => new Cause.UnknownError(cause, `${PAYLOAD} does not encode`),
            }).pipe(Effect.orDie);
            const mount = Effect.fnUntraced(function* (at: string) {
                const target = path.join(at, PAYLOAD);
                yield* fs.makeDirectory(path.dirname(target), { recursive: true });
                yield* fs.writeFile(target, archive);
            });
            const failed = yield* readDeclarations(HOST, folder).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, mounting(requested, mount)), Effect.flip);
            const [attach, eject] = yield* Ref.get(requested);
            assert.instanceOf(failed, Cause.UnknownError);
            assert.deepStrictEqual(
                [failed.message, attach?.startsWith('diskutil image attach --nobrowse --mountPoint '), eject === `diskutil eject ${attach?.split(' ')[5]}`],
                ['Assets2/xplat/CommonOMV/javascript.xml hashes to sha256 e601f35a78e2601ef14a428f8185660da1890f5e7cdb5dccb08e0aa2c85f281f in place of fe1dbf4641b8caafe332915cdebf454e165c030d7529692629138a807596cab7', true, true],
            );
        }, Effect.scoped),
    );
});
