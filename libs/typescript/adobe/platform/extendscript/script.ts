import { SourceMap } from 'node:module';
import { ObjectModelError } from '@rasm/object-model/errors';
import { transformSync } from '@swc/wasm';
import { type AnyNode, parse, type Token, tokTypes } from 'acorn';
import { full } from 'acorn-walk';
import { Array, Chunk, Effect, Match, MutableRef, Option, Order, Record, Result, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ENGINE = { ie: '6' };
const HEADER = ['(function (self) {'];
const reserved = new Map<string, boolean>();

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.String.check(Schema.isPattern(/^[^\n]+$/v));

const Reply = Schema.TaggedUnion({
    Value: { value: Schema.optionalKey(Schema.Json) },
    IllegalArgument: { message: Schema.String },
    Thrown: { message: Schema.String, number: Schema.optionalKey(Schema.Finite), line: Schema.optionalKey(Schema.Int) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReply = Schema.decodeEffect(Schema.StringFromUriComponent.pipe(Schema.decodeTo(Schema.fromJsonString(Reply))));

const decodeDiagnostic = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['  x ', Line, '\n', Schema.String.check(Schema.isPattern(/^ +$/v)), ',-[', Line, ':', Schema.Int, ':', Schema.Int, ']', Schema.String]));
const decodeMapping = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            version: Schema.Int,
            mappings: Schema.String,
            ...Struct.Record(['sources', 'sourcesContent', 'names'], Schema.String.pipe(Schema.Array, Schema.mutable, Schema.withDecodingDefaultKey(Effect.sync(() => [])))),
            ...Struct.Record(['file', 'sourceRoot'], Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')))),
        }),
    ),
);

const isReserved = (word: string) => reserved.getOrInsertComputed(word, (candidate) => ([3, 5] as const).some((ecmaVersion) => Result.isFailure(Result.try(() => parse(`a.${candidate}`, { ecmaVersion, allowReserved: 'never' })))));
const pair = ({ start, end }: { readonly start: number; readonly end: number }, open: string, close: string) => [
    { at: start, end: start, text: open, opens: true, span: start - end },
    { at: end, end, text: close, opens: false, span: end - start },
];
const rewrite = (code: string) => {
    const tokens: Token[] = [];
    const tree = parse(code, { ecmaVersion: 'latest', allowReturnOutsideFunction: true, onToken: tokens });
    const members = Array.window(tokens, 2).flatMap(([dot, member]) =>
        dot.type === tokTypes.dot && (member.type === tokTypes.name || member.type.keyword !== undefined) && isReserved(code.slice(member.start, member.end)) ? [{ at: dot.start, end: dot.end, text: '[', opens: true, span: dot.start - member.end }, ...pair(member, '"', '"]')] : [],
    );
    const walked = MutableRef.make(Chunk.empty<AnyNode>());
    full(tree, (node) => {
        MutableRef.update(walked, Chunk.append(node));
    });
    const nested = walked.pipe(MutableRef.get, Chunk.toReadonlyArray).flatMap((node) =>
        Match.value(node).pipe(
            Match.when({ type: 'LogicalExpression', operator: '||', right: { type: 'LogicalExpression', operator: '&&' } }, ({ right }) => pair(right, '(', ')')),
            Match.when({ type: 'ConditionalExpression' }, ({ consequent, alternate }) => [consequent, alternate].filter(({ type }) => type === 'ConditionalExpression').flatMap((branch) => pair(branch, '(', ')'))),
            Match.when({ type: 'Property', computed: false, key: { type: 'Identifier', name: isReserved } }, ({ key }) => pair(key, '"', '"')),
            Match.orElse(() => []),
        ),
    );
    const [rest, pieces] = Array.mapAccum(Array.sort([...members, ...nested], Order.Struct({ at: Order.Number, opens: Order.Boolean, span: Order.Number })), 0, (from, { at, end, text }) => [end, `${code.slice(from, at)}${text}`]);
    return `${pieces.join('')}${code.slice(rest)}`;
};
const ExtendScript = {
    lower: Effect.fnUntraced(function* (code: string, { filename, engine = ENGINE }: { readonly filename: string; readonly engine?: Record.ReadonlyRecord<string, string> }) {
        const jsc = { output: { charset: 'ascii' } as const, assumptions: { iterableIsArray: true } };
        const output = yield* Effect.try({
            try: () => transformSync(code, { filename, isModule: false, env: { targets: engine, exclude: ['transform-typeof-symbol'] }, jsc, sourceMaps: true }),
            catch: (cause) => Option.match(decodeDiagnostic(cause), { onNone: () => ObjectModelError.refused(`transform of ${filename}`), onSome: (parts) => ObjectModelError.thrown(parts[1], Option.some(parts[7])) })(cause),
        });
        const map = yield* Effect.fromNullishOr(output.map).pipe(Effect.orDie);
        const source = new SourceMap(yield* decodeMapping(map).pipe(Effect.orDie));
        return {
            code: Record.has(engine, 'ie') ? rewrite(output.code) : output.code,
            map,
            origin: (line: number) => {
                const entry = source.findEntry(line - 1, Number.MAX_SAFE_INTEGER);
                return 'generatedLine' in entry && entry.generatedLine === line - 1 && Number.isInteger(entry.originalLine) ? Option.some(entry.originalLine + 1) : Option.none();
            },
        };
    }),
    envelope: ({ host, polyfills, around = 'function (_, body) { return body(); }' }: { readonly host: string; readonly polyfills: string; readonly around?: string }) => ({
        engine: ENGINE,
        offset: HEADER.length,
        program: (expression: string) => `var body = ${expression};\nvar around = ${around};`,
        wrap: (lowered: string) =>
            [
                ...HEADER,
                lowered,
                "if (typeof Object.keys !== 'function') {",
                polyfills,
                '}',
                host,
                'return encodeURIComponent(host.ExtendScriptHost.reply(function () { return around(self, function () { return { result: body.call(self) }; }, host.ExtendScriptHost); }));',
                '})(this)',
            ].join('\n'),
    }),
    decode: <S extends Schema.Constraint>(success: S, subject: string) => {
        const settle = Reply.match({
            Value: ({ value }): Effect.Effect<S['Type'], Schema.SchemaError | ObjectModelError, S['DecodingServices']> => Schema.decodeEffect(success)(value),
            IllegalArgument: ({ message }) => ObjectModelError.invalid(message)(),
            Thrown: (failed) => (failed.line === undefined ? ObjectModelError.refused(subject) : ObjectModelError.thrown([subject, failed.message].filter(String.hasNonWhitespace).join(': '), Option.some(failed.line)))(failed),
        });
        return (reply: string) => Effect.flatMap(decodeReply(reply), settle);
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScript };
