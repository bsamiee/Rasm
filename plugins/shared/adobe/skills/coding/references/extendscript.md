# [EXTENDSCRIPT]

ExtendScript runs an ES3 engine (with `const`, `toSource`, and `uneval`) across InDesign `doScript`, Illustrator `do javascript`, Photoshop `do javascript`, and After Effects `DoScript`.

## [01]-[COMPILATION]

ExtendScript sources live in `*.es5.ts` files compiled under `lib: ["es5"]` with zero Effect runtime imports (type-only imports erase at build):

| [INDEX] | [STAGE]       | [CONFIGURATION]                                               | [PURPOSE]                                            |
| :-----: | :------------ | :------------------------------------------------------------ | :--------------------------------------------------- |
|  [01]   | Type check    | `lib: ["es5"]`, `include: ["**/*.es5.ts"]`                    | Enforces ES5 library surface without runtime imports |
|  [02]   | Bundle        | Rolldown `iife`, `neutral`, `generatedCode.symbols: false`    | Produces standalone IIFE without `Symbol` tags       |
|  [03]   | Lower         | `@swc/wasm` `ie: "6"`, `exclude: ["transform-typeof-symbol"]` | Lowers to ES3; `charset: "ascii"` escapes U+2028/29  |
|  [04]   | ES5 polyfills | `if (typeof Object.keys !== 'function') { ... }`              | Loads `es5-shim`/`es5-sham` on ES3, skipped on ES5   |
|  [05]   | AST rewrites  | Acorn pass over logicals, ternaries, and reserved names       | Fixes ExtendScript parser bugs swc strips or misses  |

Mandatory Acorn post-swc AST rewrites:
1. Logical precedence: wrap `b && c` in `a || b && c` as `a || (b && c)`; ExtendScript parses `(a || b) && c`, and swc strips parentheses
2. Nested ternaries: wrap nested `ConditionalExpression` consequent and alternate branches in parentheses to avoid parser errors
3. Reserved properties: rewrite `x.default` to `x["default"]` and `{ default: 1 }` to `{ "default": 1 }` for reserved words at Acorn `ecmaVersion` 3/5

- Set `jsc.assumptions.iterableIsArray: true` to lower `for...of` into index loops in place of iterator helpers
- `es5-shim` and `es5-sham` supply `Object.keys`, `Object.defineProperty`, `Array.isArray`, `Function.prototype.bind`, and `String.prototype.trim`
- Polyfills supply `Array.prototype` methods (`map`, `filter`, `reduce`, `forEach`, `indexOf`) inside `*.es5.ts` helpers

## [02]-[RUNTIME]

- Engine lacks `JSON`, `Symbol`, `let`, arrow functions, and getter literals; `toSource()` emits JS source (`undefined`, `NaN`), never JSON
- Raw U+2028 and U+2029 in string literals fail compilation in both source and JSON; `charset: "ascii"` escapes them safely
- `File.name` reads URI-encoded text (`My%20File.ai`), while `File.displayName` returns the decoded name
- `$.hiresTimer` diverges from wall time (negative intervals or minute drift); measure durations with `Date` differences
- Top-level `var` and `$.global` persist across calls; wrap every script in one IIFE
- `alert`, `confirm`, and `prompt` activate the host; shadow them via `new Function` parameters returning `undefined`, `false`, and `null`
- `with arguments` (`«class JArg»`) passes strings, numbers, booleans, and lists (`null`/objects arrive `undefined`, `osascript` `argv` as text)
- `do javascript` accepts `POSIX file "<path>"` as its direct parameter with the same `arguments`
- Uncaught throws and syntax errors answer Apple event error 5001 with no dialog and text `Error <number>: <message>.Line: <line>->  <source line>`
- Caught `Error` objects hold `number`, `message`, `line`, and `source`; report `line` only when `source` matches the evaluated body

## [03]-[ENVELOPE]

Node lowers each caller body with `sourceMaps: true`, maps thrown lines via `node:module` `SourceMap.findEntry`, wraps the lowered body with conditional ES5 polyfills and a JSON serializer, and decodes URI-encoded replies:

```ts
import { SourceMap } from 'node:module';
import { type EnvConfig, transformSync } from '@swc/wasm';

const Reply = Schema.Union([
    Schema.TaggedStruct('Value', { value: Schema.optionalKey(Schema.Json) }),
    Schema.TaggedStruct('IllegalArgument', { message: Schema.String }),
    Schema.TaggedStruct('Thrown', {
        message: Schema.String,
        number: Schema.OptionFromOptionalKey(Schema.Finite),
        line: Schema.OptionFromOptionalKey(Schema.Int),
    }),
]);
const Answer = Schema.StringFromUriComponent.pipe(Schema.decodeTo(Schema.fromJsonString(Reply)));
const SourceMapJson = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.Int,
        mappings: Schema.String,
        ...Struct.Record(['sources', 'sourcesContent', 'names'], Schema.String.pipe(Schema.Array, Schema.mutable, Schema.withDecodingDefaultKey(Effect.sync(() => [])))),
        ...Struct.Record(['file', 'sourceRoot'], Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')))),
    }),
);

const lower = Effect.fn('ExtendScript.lower')(function* (code: string, filename: string, rewrite: (js: string) => string, env?: EnvConfig) {
    const charset: 'ascii' = 'ascii';
    const jsc = { output: { charset }, assumptions: { iterableIsArray: true } };
    const output = yield* Effect.try({
        try: () =>
            transformSync(code, {
                filename,
                isModule: false,
                env: env ?? { targets: { ie: '6' }, exclude: ['transform-typeof-symbol'] },
                jsc,
                sourceMaps: true,
            }),
        catch: HostError.refused(`transform of ${filename}`),
    });
    const mapText = yield* Effect.fromNullishOr(output.map).pipe(Effect.orDie);
    const sourceMap = new SourceMap(yield* Schema.decodeEffect(SourceMapJson)(mapText).pipe(Effect.orDie));
    const origin = (line: number): Option.Option<number> => {
        const entry = sourceMap.findEntry(line - 1, Number.MAX_SAFE_INTEGER);
        return 'generatedLine' in entry && entry.generatedLine === line - 1 && Number.isInteger(entry.originalLine) ? Option.some(entry.originalLine + 1) : Option.none();
    };
    return { code: env === undefined ? rewrite(output.code) : output.code, origin };
});

const wrapEnvelope = (source: string, host: string, es5Shim: string, es5Sham: string) =>
    [
        '(function (self) {',
        source,
        "if (typeof Object.keys !== 'function') {",
        es5Shim,
        es5Sham,
        '}',
        host,
        'return encodeURIComponent(host.reply(function () { return body.call(self); }));',
        '})(this)',
    ].join('\n');
```

`source` binds `var body = ...` invoked inside `wrapEnvelope`, `rewrite` runs Acorn's post-swc AST pass, `host` holds a bundled `*.es5.ts` encoder exporting `reply` and an ASCII-escaped JSON serializer (converting non-finite numbers to `null`, omitting `undefined` keys, rejecting cycles with `TypeError`, and encoding host objects via `describe` or `String`), and `Answer` decodes replies in Node.
