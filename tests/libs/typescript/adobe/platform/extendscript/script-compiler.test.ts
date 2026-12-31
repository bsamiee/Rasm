import { runInNewContext } from 'node:vm';
import { assert, describe, it } from '@effect/vitest';
import { ScriptCompiler } from '@rasm/extendscript/script-compiler';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Array, Effect, Match, Option, Predicate, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Expression = string | { readonly op: '||' | '&&'; readonly left: Expression; readonly right: Expression } | { readonly test: Expression; readonly consequent: Expression; readonly alternate: Expression };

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

const parenthesize = (child: Expression, least: number): string => (rank(child) >= least ? print(child) : `(${print(child)})`);

const print: (expression: Expression) => string = Match.type<Expression>().pipe(
    Match.when(Predicate.isString, (name) => name),
    Match.when({ test: Match.any }, ({ test, consequent, alternate }) => `${parenthesize(test, 2)} ? ${parenthesize(consequent, 1)} : ${parenthesize(alternate, 1)}`),
    Match.when({ op: Match.any }, (logical) => `${parenthesize(logical.left, rank(logical))} ${logical.op} ${parenthesize(logical.right, rank(logical) + 1)}`),
    Match.exhaustive,
);

// --- [FIXTURES] ------------------------------------------------------------------------

const BOUND = { a: 'ink', b: 'paper', c: 'bleed', d: 'slug' } as const;

const BINDINGS = Struct.keys(BOUND).reduce<readonly Readonly<Record<string, 0 | string>>[]>(
    (rows, key) =>
        rows.flatMap((row) => [
            { ...row, [key]: 0 },
            { ...row, [key]: BOUND[key] },
        ]),
    [{}],
);

const evaluateAll = (code: string) => Array.map(BINDINGS, (bound): unknown => runInNewContext(code, { ...bound }));

const MODERN = [
    { subject: 'reserved words as member names', code: 'const preferences = {default: {delete: (a,b) => a-b}}; const style = {class: 12, new: 5}; return preferences.default.delete(style.class, style.new);', expected: 7 },
    { subject: 'reserved member name after comment holding dot', code: 'const preset = {default: "high"}; return preset./* from a.b */default;', expected: 'high' },
    { subject: 'reserved words as property keys', code: 'var row = { default: 1, new: 2, in: 3 }; return row.default + 10 * row.new + 100 * row.in;', expected: 321 },
    { subject: 'reserved words ending a grouped operand', code: 'var override = false, preset = {default: "print"}; return override || preset && preset.default;', expected: 'print' },
] as const;

const ES3 = { targets: { ie: '6' }, lineOffset: 0, program: (body: string) => `var body = ${body};`, wrap: (lowered: string) => `${lowered}\nbody();` };
const COMPILED = new ScriptCompiler(ES3);

// --- [TESTS] ---------------------------------------------------------------------------

describe(ScriptCompiler, () => {
    it.effect.each(MODERN)(
        'compiles $subject to an executable strict ES3 script',
        Effect.fnUntraced(function* ({ code, expected }) {
            const { source } = yield* COMPILED.compile(code);
            assert.strictEqual(runInNewContext(`(function () { ${code} })()`), expected);
            assert.strictEqual(runEcmaScript(source.text, 3), expected);
        }),
    );

    it.effect(
        'labels the loop a continue inside a switch leaves, as ExtendScript ends the switch alone',
        Effect.fnUntraced(function* () {
            const { source } = yield* COMPILED.compile('let total = 0;\nfor (const ink of [1, 2, 3]) {\n    switch (ink) {\n        case 2:\n            continue;\n        default:\n            total += ink;\n    }\n    total += 10;\n}\nreturn total;');
            assert.match(source.text, /continue \w+;/v);
            assert.strictEqual(runEcmaScript(source.text, 3), 24);
        }),
    );

    it.effect.prop(
        'keeps what every || && ?: expression evaluates to',
        { expression: Expression },
        Effect.fnUntraced(function* ({ expression }) {
            const { source } = yield* COMPILED.compile(`return ${print(expression)};`);
            assert.deepStrictEqual(evaluateAll(source.text), evaluateAll(`${print(expression)};`));
        }),
    );

    it.effect(
        'keeps the syntax a modern engine runs, which ExtendScript refuses, and awaits a body where the engine does',
        Effect.fnUntraced(function* () {
            const { source } = yield* new ScriptCompiler({ ...ES3, targets: { chrome: '120' }, async: true }).compile('const preset = { default: "paper" };\nreturn null ?? await Promise.resolve(preset.default);');
            assert.strictEqual(yield* Effect.promise(() => Promise.resolve(runInNewContext(source.text))), 'paper');
            assert.throws(() => {
                runEcmaScript(source.text, 3);
            }, SyntaxError);
        }),
    );

    it.effect(
        'answers alert with undefined, confirm with false, and prompt with null inside a body, reaching no host dialog',
        Effect.fnUntraced(function* () {
            const { source } = yield* COMPILED.compile("return [alert('saved') === undefined, confirm('replace?'), prompt('name', 'untitled')].join();");
            const openDialog = (): never => {
                throw new Error('host dialog');
            };
            assert.strictEqual(runEcmaScript(source.text, 3, { alert: openDialog, confirm: openDialog, prompt: openDialog }), 'true,false,');
        }),
    );

    it.effect(
        'names each regular expression that can hang ExtendScript or match wrongly there at its line of the body, and none for a modern engine',
        Effect.fnUntraced(function* () {
            const body = 'const names = [1].concat(2); const safe = /^(?:a|b)+$/;\nconst hanging = /(?:a?|b)+/;\nreturn /(a|(b|c))*/.test(String(names));';
            const { risks = [] } = yield* COMPILED.compile(body);
            assert.deepStrictEqual(risks.map(Struct.pick(['hangs', 'line'])), [
                { hangs: true, line: Option.some(2) },
                { hangs: false, line: Option.some(3) },
            ]);
            assert.deepStrictEqual((yield* new ScriptCompiler({ ...ES3, targets: { chrome: '120' } }).compile(body)).risks, []);
        }),
    );

    it.effect(
        'reports a syntax error at its line of the body',
        Effect.fnUntraced(function* () {
            const failure = yield* Effect.flip(COMPILED.compile('var good = 1;\nvar other = good;\nvar broken = ;'));
            assert.deepStrictEqual(failure.reason, { _tag: 'Thrown', line: Option.some(3) });
            assert.include(failure.subject, 'Expression expected');
        }),
    );

    it.effect(
        'maps a line of the source sent to its line of the body past the lines written before it, and any other line to none',
        Effect.fnUntraced(function* () {
            const { label, source } = yield* new ScriptCompiler({ ...ES3, lineOffset: 2, wrap: (lowered, heading) => `// ${heading}\n//\n${lowered}\n// end` }).compile("\n  const first: number = 1; const second = first + 1;\nthrow new Error('marked ' + second);");
            const lines = source.text.split('\n');
            const line = lines.findIndex((text) => text.includes('marked')) + 1;
            assert.deepStrictEqual([label, lines[0]], ['Run const first: number = 1; const second = first + 1;', `// ${label}`]);
            assert.notStrictEqual(line, 5);
            assert.deepStrictEqual([source.line(line), source.line(1), source.line(lines.length)], [Option.some(3), Option.none(), Option.none()]);
        }),
    );
});
