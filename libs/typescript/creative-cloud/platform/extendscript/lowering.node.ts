import { SourceMap } from 'node:module';
import { HostError } from '@rasm/object-model/host-object';
import { type EnvConfig, transformSync } from '@swc/wasm';
import { parse, type Token, tokTypes } from 'acorn';
import { simple } from 'acorn-walk';
import { Array, Effect, Function, Option, Order, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASSUMED = { assumptions: { iterableIsArray: true } };
const RESERVED =
    /^(?:abstract|boolean|break|byte|case|catch|char|class|const|continue|debugger|default|delete|do|double|else|enum|export|extends|false|final|finally|float|for|function|goto|if|implements|import|in|instanceof|int|interface|long|native|new|null|package|private|protected|public|return|short|static|super|switch|synchronized|this|throw|throws|transient|true|try|typeof|var|void|volatile|while|with)$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Diagnostic = Schema.TemplateLiteralParser(['  x ', Schema.String, '\n   ,-[', Schema.Int, ':', Schema.Int, ']', Schema.String]).annotate({ description: 'String @swc/wasm throws on a transform failure' });
const Mapping = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.Int,
        sources: Schema.String.pipe(Schema.Array, Schema.mutable),
        sourcesContent: Schema.String.pipe(Schema.Array, Schema.mutable, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        names: Schema.String.pipe(Schema.Array, Schema.mutable),
        mappings: Schema.String,
        file: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed(''))),
        sourceRoot: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed(''))),
    }),
);
const Entry = Schema.Struct({ generatedLine: Schema.Int, originalLine: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const toExtendScript = (code: string): string => {
    const tokens: Token[] = [];
    const tree = parse(code, { ecmaVersion: 'latest', allowReturnOutsideFunction: true, onToken: tokens });
    const wraps: (readonly [number, number, string, number, string])[] = Array.filterMap(Array.window(tokens, 2), ([dot, member]) => (dot.type === tokTypes.dot && RESERVED.test(code.slice(member.start, member.end)) ? Result.succeed([dot.start, member.start, '["', member.end, '"]'] as const) : Result.failVoid));
    simple(tree, {
        LogicalExpression: ({ operator, right }) => {
            if (operator === '||' && right.type === 'LogicalExpression' && right.operator === '&&') {
                wraps.push([right.start, right.start, '(', right.end, ')']);
            }
        },
        ConditionalExpression: ({ consequent, alternate }) => {
            wraps.push(...Array.filterMap([consequent, alternate], ({ type, start, end }) => (type === 'ConditionalExpression' ? Result.succeed([start, start, '(', end, ')'] as const) : Result.failVoid)));
        },
        Property: ({ key, computed }) => {
            if (!computed && key.type === 'Identifier' && RESERVED.test(key.name)) {
                wraps.push([key.start, key.start, '"', key.end, '"']);
            }
        },
    });
    const edits = Array.flatMap(wraps, ([from, start, open, end, close]) => [
        { at: from, end: start, text: open, key: [from, true, from - end] as const },
        { at: end, end, text: close, key: [end, false, end - from] as const },
    ]);
    const [rest, pieces] = Array.mapAccum(Array.sortWith(edits, Struct.get('key'), Order.Tuple([Order.Number, Order.Boolean, Order.Number])), 0, (from, { at, end, text }) => [end, `${code.slice(from, at)}${text}`]);
    return `${pieces.join('')}${code.slice(rest)}`;
};
const lower = Object.assign(
    (code: string, { rewrite = Function.identity, ...env }: EnvConfig & { readonly rewrite?: (code: string) => string }, syntax: 'typescript' | 'ecmascript' = 'ecmascript') =>
        Effect.try({
            try: () => Struct.evolve(transformSync(code, { isModule: false, env, jsc: { parser: { syntax }, ...ASSUMED }, sourceMaps: true }), { code: rewrite }),
            catch: (cause) => Option.match(Schema.decodeUnknownOption(Diagnostic)(cause), { onNone: () => HostError.refused(`${syntax} transform`), onSome: ([, text, , line]) => HostError.thrown(text, Option.some(line)) })(cause),
        }),
    { extendscript: { targets: { ie: '6' }, exclude: ['transform-typeof-symbol'], rewrite: toExtendScript } },
);
const originalLine = (map: string | undefined) =>
    Effect.map(Effect.orDie(Schema.decodeUnknownEffect(Mapping)(map)), (mapping) => {
        const source = new SourceMap(mapping);
        return (line: number) =>
            Schema.decodeUnknownOption(Entry)(source.findEntry(line - 1, Number.MAX_SAFE_INTEGER)).pipe(
                Option.filter((entry) => entry.generatedLine === line - 1),
                Option.map((entry) => entry.originalLine + 1),
            );
    });
const ExtendScriptEnvelope = {
    offset: 1,
    around: String(<A>(_: unknown, body: () => A): A => body()),
    program: (expression: string, around: string) => `var body = ${expression};\nvar around = ${around};`,
    wrap: (source: string, host: string, shim: string, sham: string) =>
        ['(function (self) {', source, "if (typeof Object.keys !== 'function') {", shim, sham, '}', host, 'return encodeURIComponent(host.reply(function () { return around(self, function () { return { result: body.call(self) }; }, host); }));', '})(this)'].join('\n'),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptEnvelope, lower, originalLine };
