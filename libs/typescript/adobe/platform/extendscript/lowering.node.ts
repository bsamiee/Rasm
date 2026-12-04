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

const Diagnostic = Schema.TemplateLiteralParser(['  x ', Schema.String, '\n   ,-[', Schema.String, ':', Schema.Int, ':', Schema.Int, ']', Schema.String]);
const Mapping = Schema.fromJsonString(
    Schema.Struct({ version: Schema.Int, mappings: Schema.String, ...Struct.Record(['sources', 'sourcesContent', 'names'], Schema.String.pipe(Schema.Array, Schema.mutable)), ...Struct.Record(['file', 'sourceRoot'], Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')))) }),
);
const Entry = Schema.Struct({ generatedLine: Schema.Int, originalLine: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const lower = Object.assign(
    Effect.fnUntraced(function* (code: string, filename: string, { rewrite = Function.identity, ...env }: EnvConfig & { readonly rewrite?: (code: string) => string }) {
        const output = yield* Effect.try({
            try: () => transformSync(code, { filename, isModule: false, env, jsc: { output: { charset: 'ascii' }, ...ASSUMED }, sourceMaps: true }),
            catch: (cause) => Option.match(Schema.decodeUnknownOption(Diagnostic)(cause), { onNone: () => HostError.refused(`transform of ${filename}`), onSome: (parts) => HostError.thrown(parts[1], Option.some(parts[5])) })(cause),
        });
        const map = yield* Effect.fromNullishOr(output.map).pipe(Effect.orDie);
        const source = new SourceMap(yield* Schema.decodeEffect(Mapping)(map).pipe(Effect.orDie));
        return {
            code: rewrite(output.code),
            map,
            origin: (line: number) => Schema.decodeUnknownOption(Entry)(source.findEntry(line - 1, Number.MAX_SAFE_INTEGER)).pipe(Option.filterMap(({ generatedLine, originalLine }) => (generatedLine === line - 1 ? Result.succeed(originalLine + 1) : Result.failVoid))),
        };
    }),
    {
        extendscript: {
            targets: { ie: '6' },
            exclude: ['transform-typeof-symbol'],
            rewrite: (code: string) => {
                const tokens: Token[] = [];
                const tree = parse(code, { ecmaVersion: 'latest', allowReturnOutsideFunction: true, onToken: tokens });
                const wraps: (readonly [number, number, string, number, string])[] = Array.filterMap(Array.window(tokens, 2), ([dot, member]) =>
                    dot.type === tokTypes.dot && RESERVED.test(code.slice(member.start, member.end)) ? Result.succeed([dot.start, member.start, '["', member.end, '"]'] as const) : Result.failVoid,
                );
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
                    { at: from, end: start, text: open, opens: true, span: from - end },
                    { at: end, end, text: close, opens: false, span: end - from },
                ]);
                const [rest, pieces] = Array.mapAccum(Array.sort(edits, Order.Struct({ at: Order.Number, opens: Order.Boolean, span: Order.Number })), 0, (from, { at, end, text }) => [end, `${code.slice(from, at)}${text}`]);
                return `${pieces.join('')}${code.slice(rest)}`;
            },
        },
    },
);
const ExtendScriptEnvelope = {
    offset: 1,
    around: String((_: unknown, body: () => unknown) => body()),
    program: (expression: string, around: string) => `var body = ${expression};\nvar around = ${around};`,
    wrap: (source: string, host: string, shim: string, sham: string) =>
        ['(function (self) {', source, "if (typeof Object.keys !== 'function') {", shim, sham, '}', host, 'return encodeURIComponent(host.reply(function () { return around(self, function () { return { result: body.call(self) }; }, host); }));', '})(this)'].join('\n'),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptEnvelope, lower };
