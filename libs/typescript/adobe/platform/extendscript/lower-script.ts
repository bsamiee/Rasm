import { SourceMap } from 'node:module';
import { ObjectModelError } from '@rasm/object-model/errors';
import { transformSync } from '@swc/wasm';
import { type MemberExpression, parse } from 'acorn';
import { simple } from 'acorn-walk';
import { Effect, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { findRegExpRisks, protectCompatibility } from 'extendscript-compat';
import { MagicString } from 'magic-string';

// --- [VALUES] --------------------------------------------------------------------------

const DIAGNOSTIC = /^ +x (?<message>[^\n]+)\n +,-\[[^\n]+:(?<line>\d+):\d+\]/v;

const reserved = new Map<string, boolean>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMapping = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ version: Schema.Int, mappings: Schema.String, ...Struct.Record(['sources', 'sourcesContent', 'names'], Schema.String.pipe(Schema.Array, Schema.mutable)) })));

const isReserved = (word: string) => reserved.getOrInsertComputed(word, (candidate) => ([3, 5] as const).some((ecmaVersion) => Result.isFailure(Result.try(() => parse(`a.${candidate}`, { ecmaVersion, allowReserved: 'never' })))));

const quoteReserved = (code: string) => {
    const edits = new MagicString(code);
    const quoteName = (computed: boolean, name: MemberExpression['property'], start: number, format: (word: string) => string) => {
        if (!computed && name.type === 'Identifier' && isReserved(name.name)) {
            edits.update(start, name.end, format(name.name));
        }
    };
    simple(parse(code, { ecmaVersion: 'latest', allowReturnOutsideFunction: true, preserveParens: true }), {
        MemberExpression: ({ computed, object, property }) => {
            quoteName(computed, property, object.end, (word) => `["${word}"]`);
        },
        Property: ({ computed, key }) => {
            quoteName(computed, key, key.start, (word) => `"${word}"`);
        },
    });
    return edits.toString();
};

const lowerScript = Effect.fnUntraced(function* (code: string, { filename, targets = { ie: '6' }, minify = false }: { readonly filename: string; readonly targets?: Record.ReadonlyRecord<string, string>; readonly minify?: boolean }) {
    const refusal = ObjectModelError.refused(`transform of ${filename}`);
    const jsc = { output: { charset: 'ascii' }, assumptions: { iterableIsArray: true }, minify: { compress: false, mangle: minify, format: { asciiOnly: true, comments: { regex: String.raw`^@(include|includepath|script|strict|target|targetengine)\b` } } } } as const;
    const output = yield* Effect.try({
        try: () => transformSync(code, { filename, isModule: false, minify, env: { targets, exclude: ['transform-typeof-symbol'] }, jsc, sourceMaps: true }),
        catch: (cause) => {
            const { message, line } = DIAGNOSTIC.exec(Predicate.isString(cause) ? cause : '')?.groups ?? {};
            return (message === undefined ? refusal : ObjectModelError.thrown(message, Option.some(Number(line))))(cause);
        },
    });
    const map = yield* Effect.fromNullishOr(output.map).pipe(Effect.orDie);
    const source = new SourceMap({ file: filename, sourceRoot: '', ...(yield* Effect.orDie(decodeMapping(map))) });
    const { text, risks } = yield* Record.has(targets, 'ie') ? Effect.try({ try: () => ({ text: protectCompatibility(quoteReserved(output.code)).code, risks: findRegExpRisks(output.code) }), catch: refusal }) : Effect.succeed({ text: output.code, risks: [] });
    return {
        code: text,
        risks,
        map,
        origin: (line: number) => {
            const entry = source.findEntry(line - 1, Number.MAX_SAFE_INTEGER);
            return 'generatedLine' in entry && entry.generatedLine === line - 1 && Number.isInteger(entry.originalLine) ? Option.some(entry.originalLine + 1) : Option.none();
        },
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { lowerScript };
