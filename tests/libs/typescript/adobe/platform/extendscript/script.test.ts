import { runInNewContext } from 'node:vm';
import { assert, describe, it } from '@effect/vitest';
import { ExtendScript } from '@rasm/extendscript/script';
import { ObjectModelError } from '@rasm/object-model/errors';
import { ScriptVm } from '@rasm/testing/adobe/script-vm';
import { parse } from 'acorn';
import { Array, Cause, Effect, Match, Option, Predicate, Schema, Struct } from 'effect';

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
    { named: 'reserved words as member names', code: 'const preferences = {default: {delete: (a,b) => a-b}}; const style = {class: 12, new: 5}; preferences.default.delete(style.class, style.new);', expected: 7 },
    { named: 'reserved member name after comment holding dot', code: 'const preset = {default: "high"}; preset./* from a.b */default;', expected: 'high' },
    { named: 'reserved words as property keys', code: 'var row = { default: 1, new: 2, in: 3 }; row.default + 10 * row.new + 100 * row.in;', expected: 321 },
    { named: 'reserved words ending a grouped operand', code: 'var override = false, preset = {default: "print"}; override || preset && preset.default;', expected: 'print' },
] as const;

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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ExtendScript.lower, () => {
    it.effect.each(MODERN)(
        'lowers $named to an executable strict ES3 script',
        Effect.fnUntraced(function* ({ code, expected }) {
            const { code: lowered } = yield* ExtendScript.lower(code, 'body.js');
            yield* Effect.try({ try: () => parse(lowered, ES3), catch: (cause) => new Cause.UnknownError(cause, lowered) });
            assert.strictEqual((yield* ScriptVm.run(code)).result, expected);
            assert.strictEqual((yield* ScriptVm.run(lowered, { es5: true })).result, expected);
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
            assert.strictEqual((yield* ScriptVm.run(modern)).result, 'paper');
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
