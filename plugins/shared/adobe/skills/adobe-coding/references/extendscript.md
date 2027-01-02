# [EXTENDSCRIPT]

ExtendScript runs an ES3 engine (with `const`, `toSource`, and `uneval`) across InDesign `doScript`, Illustrator `do javascript`, Photoshop `do javascript`, and After Effects `DoScript`.

## [01]-[COMPILATION]

ExtendScript sources pass five stages, and type-only imports erase at build:

| [INDEX] | [STAGE]       | [CONFIGURATION]                                               | [PURPOSE]                                           |
| :-----: | :------------ | :------------------------------------------------------------ | :-------------------------------------------------- |
|  [01]   | Type check    | `lib: ["es5"]`, `include: ["**/*.es5.ts"]`                    | Limits sources to members polyfills supply          |
|  [02]   | Bundle        | Rolldown `iife`, `neutral`, `generatedCode.symbols: false`    | Produces standalone IIFE without `Symbol` tags      |
|  [03]   | Lower         | `@swc/wasm` `ie: "6"`, `exclude: ["transform-typeof-symbol"]` | Lowers to ES3; `charset: "ascii"` escapes U+2028/29 |
|  [04]   | ES5 polyfills | `if (typeof Object.keys !== 'function') { ... }`              | Loads `es5-shim`/`es5-sham` on ES3, skipped on ES5  |
|  [05]   | AST rewrites  | Acorn pass over reserved names, then `extendscript-compat`    | Fixes ExtendScript parser bugs swc strips or misses |

Rewrites run over swc output, all but the last by `protectCompatibility(code)` of `extendscript-compat`:
1. Logical precedence: `a || b && c` becomes `a || (b && c)`, as ExtendScript reads `(a || b) && c` and swc strips parentheses
2. Nested ternaries: a `ConditionalExpression` branch of another takes parentheses, as ExtendScript fails to parse it otherwise
3. `continue` inside a `switch` inside a loop takes the loop's label, as ExtendScript leaves the `switch` alone and runs the rest of the loop body
4. `\x2D` in a regex class becomes `\-`, `in` inside a `for` initializer takes parentheses, and raw U+200C, U+200D, and U+FEFF in text become escapes
5. Reserved words of Acorn `ecmaVersion` 3 or 5: `x.default` becomes `x["default"]`, and `{ default: 1 }` becomes `{ "default": 1 }`

- Keep only directive comments (`//@include`, `//@targetengine`) through a `jsc.minify.format.comments` regex, as `comments: false` drops the included file and `protectCompatibility` throws on a raw U+200C, U+200D, or U+FEFF inside a comment
- `findRegExpRisks(code)` names each regular expression that hangs the engine or matches wrongly, by kind and line
- Set `jsc.assumptions.iterableIsArray: true` to lower `for...of` into index loops in place of iterator helpers
- `es5-shim` supplies `Array`, `Function`, `String`, and `Date` members with `Object.keys`, and `es5-sham` every other static member of `Object`

## [02]-[RUNTIME]

- Engine lacks `JSON`, `Symbol`, `let`, arrow functions, and getter literals; `toSource()` emits JS source (`undefined`, `NaN`), never JSON
- Raw U+2028 and U+2029 in string literals fail compilation in both source and JSON
- `File.name` reads URI-encoded text (`My%20File.ai`), while `File.displayName` returns the decoded name
- `$.hiresTimer` diverges from wall time (negative intervals or minute drift); measure durations with `Date` differences
- Top-level `var` and `$.global` persist across calls; wrap every script in one IIFE
- `alert`, `confirm`, and `prompt` activate the host; shadow them via `new Function` parameters returning `undefined`, `false`, and `null`
- `with arguments` (`«class JArg»`) passes strings, numbers, booleans, and lists (`null`/objects arrive `undefined`, `osascript` `argv` as text)
- `do javascript` accepts `POSIX file "<path>"` as its direct parameter with the same `arguments`
- Uncaught throws and syntax errors answer Apple event error 5001 with no dialog and text `Error <number>: <message>.Line: <line>->  <source line>`
- Caught `Error` objects hold `number`, `message`, `line`, and `source`; report `line` only when `source` matches the evaluated body

## [03]-[ENVELOPE]

Node lowers each caller body, wraps it with conditional polyfills and a JSON serializer, and decodes one URI-encoded reply:

```ts
import { SourceMap } from 'node:module';
import { transformSync } from '@swc/wasm';

const Reply = Schema.TaggedUnion({
    Value: { value: Schema.optionalKey(Schema.Json) },
    IllegalArgument: { message: Schema.String },
    Thrown: {
        message: Schema.String,
        number: Schema.OptionFromOptionalKey(Schema.Finite),
        line: Schema.OptionFromOptionalKey(Schema.Int),
    },
});
const Answer = Schema.StringFromUriComponent.pipe(Schema.decodeTo(Schema.fromJsonString(Reply)));
const SourceMapJson = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.Int,
        mappings: Schema.String,
        ...Struct.Record(['sources', 'sourcesContent', 'names'], Schema.String.pipe(Schema.Array, Schema.mutable, Schema.withDecodingDefaultKey(Effect.sync(() => [])))),
        ...Struct.Record(['file', 'sourceRoot'], Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')))),
    }),
);

const MappedLine = Schema.Struct({ generatedLine: Schema.Int, originalLine: Schema.Int });

const comments = { regex: String.raw`^@(include|includepath|script|strict|target|targetengine)\b` };

const lower = Effect.fn('ExtendScript.lower')(function* (code: string, filename: string, rewrite: (js: string) => string) {
    const jsc = { output: { charset: 'ascii' }, assumptions: { iterableIsArray: true }, minify: { compress: false, mangle: false, format: { comments } } } as const;
    const output = yield* Effect.try({
        try: () =>
            transformSync(code, {
                filename,
                isModule: false,
                env: { targets: { ie: '6' }, exclude: ['transform-typeof-symbol'] },
                jsc,
                sourceMaps: true,
            }),
        catch: HostError.refused(`transform of ${filename}`),
    });
    const mapText = yield* Effect.fromNullishOr(output.map).pipe(Effect.orDie);
    const sourceMap = new SourceMap(yield* Schema.decodeEffect(SourceMapJson)(mapText).pipe(Effect.orDie));
    return {
        code: rewrite(output.code),
        origin: (line: number) =>
            Schema.decodeUnknownOption(MappedLine)(sourceMap.findEntry(line - 1, Infinity)).pipe(
                Option.filter(({ generatedLine }) => generatedLine === line - 1),
                Option.map(({ originalLine }) => originalLine + 1),
            ),
    };
});

const wrapEnvelope = (source: string, host: string, polyfills: string) =>
    [
        '(function (self) {',
        source,
        "if (typeof Object.keys !== 'function') {",
        polyfills,
        '}',
        host,
        'return encodeURIComponent(host.reply(function () { return body.call(self); }));',
        '})(this)',
    ].join('\n');
```

Snippet placeholders:
- `source` binds `var body = ...`, and `rewrite` runs AST rewrites
- `host` holds a bundled encoder exporting `reply`, with an ASCII-escaping JSON serializer encoding host objects through `describe` or `String`
- Serializer converts non-finite numbers to `null`, omits `undefined` keys, and rejects cycles with `TypeError`
- `origin` maps a thrown line to its caller line, reading `None` for a line swc added, as `findEntry` extrapolates from an earlier line
