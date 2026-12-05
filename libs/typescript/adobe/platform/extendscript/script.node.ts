import { SourceMap } from 'node:module';
import { HostError } from '@rasm/object-model/host-error';
import { type EnvConfig, transformSync } from '@swc/wasm';
import { parse, type Token, tokTypes } from 'acorn';
import { simple } from 'acorn-walk';
import { Array, Effect, Option, Order, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEADER = ['(function (self) {'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Line = Schema.String.check(Schema.isPattern(/^[^\n]+$/u));
const Diagnostic = Schema.TemplateLiteralParser(['  x ', Line, '\n', Schema.String.check(Schema.isPattern(/^ +$/u)), ',-[', Line, ':', Schema.Int, ':', Schema.Int, ']', Schema.String]);
const Mapping = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.Int,
        mappings: Schema.String,
        ...Struct.Record(['sources', 'sourcesContent', 'names'], Schema.String.pipe(Schema.Array, Schema.mutable, Schema.withDecodingDefaultKey(Effect.sync(() => [])))),
        ...Struct.Record(['file', 'sourceRoot'], Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')))),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const reserved = new Map<string, boolean>();
const isReserved = (word: string) =>
    reserved.getOrInsertComputed(word, (candidate) =>
        ([3, 5] as const).some((ecmaVersion) => {
            try {
                parse(`a.${candidate}`, { ecmaVersion, allowReserved: 'never' });
                return false;
            } catch {
                return true;
            }
        }),
    );
const pair = (at: number, open: string, end: number, close: string) => [
    { at, end: at, text: open, opens: true, span: at - end },
    { at: end, end, text: close, opens: false, span: end - at },
];
const rewrite = (code: string) => {
    const tokens: Token[] = [];
    const tree = parse(code, { ecmaVersion: 'latest', allowReturnOutsideFunction: true, onToken: tokens });
    const edits = Array.window(tokens, 2).flatMap(([dot, member]) =>
        dot.type === tokTypes.dot && (member.type === tokTypes.name || member.type.keyword !== undefined) && isReserved(code.slice(member.start, member.end)) ? [{ at: dot.start, end: dot.end, text: '[', opens: true, span: dot.start - member.end }, ...pair(member.start, '"', member.end, '"]')] : [],
    );
    simple(tree, {
        LogicalExpression: ({ operator, right }) => {
            if (operator === '||' && right.type === 'LogicalExpression' && right.operator === '&&') {
                edits.push(...pair(right.start, '(', right.end, ')'));
            }
        },
        ConditionalExpression: ({ consequent, alternate }) => {
            edits.push(...[consequent, alternate].flatMap((branch) => (branch.type === 'ConditionalExpression' ? pair(branch.start, '(', branch.end, ')') : [])));
        },
        Property: ({ key, computed }) => {
            if (!computed && key.type === 'Identifier' && isReserved(key.name)) {
                edits.push(...pair(key.start, '"', key.end, '"'));
            }
        },
    });
    const [rest, pieces] = Array.mapAccum(Array.sort(edits, Order.Struct({ at: Order.Number, opens: Order.Boolean, span: Order.Number })), 0, (from, { at, end, text }) => [end, `${code.slice(from, at)}${text}`]);
    return `${pieces.join('')}${code.slice(rest)}`;
};
const ExtendScript = {
    offset: HEADER.length,
    lower: Effect.fnUntraced(function* (code: string, filename: string, env?: EnvConfig) {
        const jsc = { output: { charset: 'ascii' } as const, assumptions: { iterableIsArray: true } };
        const output = yield* Effect.try({
            try: () => transformSync(code, { filename, isModule: false, env: env ?? { targets: { ie: '6' }, exclude: ['transform-typeof-symbol'] }, jsc, sourceMaps: true }),
            catch: (cause) => Option.match(Schema.decodeUnknownOption(Diagnostic)(cause), { onNone: () => HostError.refused(`transform of ${filename}`), onSome: (parts) => HostError.thrown(parts[1], Option.some(parts[7])) })(cause),
        });
        const map = yield* Effect.fromNullishOr(output.map).pipe(Effect.orDie);
        const source = new SourceMap(yield* Schema.decodeEffect(Mapping)(map).pipe(Effect.orDie));
        return {
            code: env === undefined ? rewrite(output.code) : output.code,
            map,
            origin: (line: number) => {
                const entry = source.findEntry(line - 1, Number.MAX_SAFE_INTEGER);
                return 'generatedLine' in entry && entry.generatedLine === line - 1 && Number.isInteger(entry.originalLine) ? Option.some(entry.originalLine + 1) : Option.none();
            },
        };
    }),
    program: (expression: string, around = 'function (_, body) { return body(); }') => `var body = ${expression};\nvar around = ${around};`,
    wrap: (source: string, host: string, shim: string, sham: string) =>
        [...HEADER, source, "if (typeof Object.keys !== 'function') {", shim, sham, '}', host, 'return encodeURIComponent(host.ExtendScriptHost.reply(function () { return around(self, function () { return { result: body.call(self) }; }, host.ExtendScriptHost); }));', '})(this)'].join('\n'),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScript };
