import { SourceMap } from 'node:module';
import { ObjectModelError } from '@rasm/object-model/errors';
import { transformSync } from '@swc/wasm';
import { type AnyNode, parse } from 'acorn';
import { full } from 'acorn-walk';
import { Array, Chunk, Effect, Match, MutableRef, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { protectCompatibility } from 'extendscript-compat';

// --- [VALUES] --------------------------------------------------------------------------

const reserved = new Map<string, boolean>();

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.String.check(Schema.isPattern(/^[^\n]+$/v));

// --- [OPERATIONS] ----------------------------------------------------------------------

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
const quoteReserved = (code: string) => {
    const nodes = MutableRef.make(Chunk.empty<AnyNode>());
    full(parse(code, { ecmaVersion: 'latest', allowReturnOutsideFunction: true, preserveParens: true }), (node) => {
        MutableRef.update(nodes, Chunk.append(node));
    });
    const quoted = nodes.pipe(MutableRef.get, Chunk.toReadonlyArray).flatMap((node) =>
        Match.value(node).pipe(
            Match.when({ type: 'MemberExpression', computed: false, property: { type: 'Identifier', name: isReserved } }, ({ object, property }) => [{ start: object.end, end: property.end, text: `["${property.name}"]` }]),
            Match.when({ type: 'Property', computed: false, key: { type: 'Identifier', name: isReserved } }, ({ key }) => [{ start: key.start, end: key.end, text: `"${key.name}"` }]),
            Match.orElse(() => []),
        ),
    );
    const [rest, pieces] = Array.mapAccum(Array.sortWith(quoted, Struct.get('start'), Order.Number), 0, (from, { start, end, text }) => [end, `${code.slice(from, start)}${text}`]);
    return `${pieces.join('')}${code.slice(rest)}`;
};
const lower = Effect.fnUntraced(function* (code: string, { filename, engine = { ie: '6' }, minify = false }: { readonly filename: string; readonly engine?: Record.ReadonlyRecord<string, string>; readonly minify?: boolean }) {
    const refused = ObjectModelError.refused(`transform of ${filename}`);
    const jsc = { output: { charset: 'ascii' }, assumptions: { iterableIsArray: true }, minify: { compress: false, mangle: minify, format: { asciiOnly: true, comments: false } } } as const;
    const output = yield* Effect.try({
        try: () => transformSync(code, { filename, isModule: false, minify, env: { targets: engine, exclude: ['transform-typeof-symbol'] }, jsc, sourceMaps: true }),
        catch: (cause) => Option.match(decodeDiagnostic(cause), { onNone: () => refused, onSome: (parts) => ObjectModelError.thrown(parts[1], Option.some(parts[7])) })(cause),
    });
    const map = yield* Effect.fromNullishOr(output.map).pipe(Effect.orDie);
    const source = new SourceMap(yield* decodeMapping(map).pipe(Effect.orDie));
    return {
        code: Record.has(engine, 'ie') ? yield* Effect.try({ try: () => protectCompatibility(quoteReserved(output.code)).code, catch: refused }) : output.code,
        map,
        origin: (line: number) => {
            const entry = source.findEntry(line - 1, Number.MAX_SAFE_INTEGER);
            return 'generatedLine' in entry && entry.generatedLine === line - 1 && Number.isInteger(entry.originalLine) ? Option.some(entry.originalLine + 1) : Option.none();
        },
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { lower };
