import { Array, Data, Effect, Function, Option, type Record, String } from 'effect';
import { Base64 } from 'effect/encoding';
import type { RegExpRiskDiagnostic } from 'extendscript-compat';
import { CompiledScript } from '#/compiled-script';
import { lowerScript } from '#/lower-script';

// --- [VALUES] --------------------------------------------------------------------------

const RISKS = {
    'regexp-optional-alternative-repeat': { hangs: true, message: 'ExtendScript can hang on a repeated group of alternatives with an optional part' },
    'regexp-nested-alternative-repeat': { hangs: false, message: 'ExtendScript can match a repeated group of nested alternatives wrongly' },
} satisfies Record.ReadonlyRecord<RegExpRiskDiagnostic['kind'], { readonly hangs: boolean; readonly message: string }>;

// --- [TYPES] ---------------------------------------------------------------------------

class ScriptCompiler extends Data.Class<{
    readonly targets: Record.ReadonlyRecord<string, string>;
    readonly lineOffset?: number | undefined;
    readonly program?: ((body: string) => string) | undefined;
    readonly wrap?: ((lowered: string, label: string, map: string) => string) | undefined;
    readonly async?: boolean | undefined;
}> {
    readonly compile = Effect.fn('ScriptCompiler.compile')(function* (this: ScriptCompiler, body: string) {
        const { targets, lineOffset = 0, program = Function.identity, wrap = (lowered, _label, encoded) => `${lowered}\n//# sourceMappingURL=data:application/json;base64,${Base64.encode(encoded)}`, async = false } = this;
        const label = `Run ${Array.findFirst(String.linesIterator(body), String.hasNonWhitespace).pipe(Option.match({ onNone: () => 'script', onSome: String.trim }))}`;
        const typedProgram = { text: program(`((alert, confirm, prompt) => ${async ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`), line: (programLine: number) => Option.liftPredicate(programLine - 1, (bodyLine) => bodyLine > 0) };
        const { code, risks, map, origin } = yield* lowerScript(typedProgram.text, { filename: 'body.ts', targets }).pipe(Effect.mapError((error) => new CompiledScript({ label, program: typedProgram, source: typedProgram }).locate(error)));
        return new CompiledScript({ label, program: typedProgram, source: { text: wrap(code, label, map), line: (sourceLine) => Option.flatMap(origin(sourceLine - lineOffset), typedProgram.line) }, risks: risks.map(({ kind, line }) => ({ ...RISKS[kind], line: Option.flatMap(origin(line), typedProgram.line) })) });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptCompiler };
