import { Array, Data, Effect, Function, Option, type Record, String } from 'effect';
import { Base64 } from 'effect/encoding';
import type { RegExpRiskDiagnostic } from 'extendscript-compat';
import { CompiledScript } from '#/compiled-script';
import { lower } from '#/lower';

// --- [VALUES] --------------------------------------------------------------------------

const RISKS = {
    'regexp-optional-alternative-repeat': { hangs: true, message: 'ExtendScript can hang on a repeated group of alternatives with an optional part' },
    'regexp-nested-alternative-repeat': { hangs: false, message: 'ExtendScript can match a repeated group of nested alternatives wrongly' },
} satisfies Record.ReadonlyRecord<RegExpRiskDiagnostic['kind'], { readonly hangs: boolean; readonly message: string }>;

// --- [TYPES] ---------------------------------------------------------------------------

class ScriptEngine extends Data.Class<{
    readonly targets: Record.ReadonlyRecord<string, string>;
    readonly offset?: number | undefined;
    readonly program?: ((body: string) => string) | undefined;
    readonly wrap?: ((lowered: string, label: string, map: string) => string) | undefined;
    readonly awaits?: boolean | undefined;
}> {
    readonly compile = Effect.fn('ScriptEngine.compile')(function* (this: ScriptEngine, body: string) {
        const { targets, offset = 0, program = Function.identity, wrap = (lowered, _label, encoded) => `${lowered}\n//# sourceMappingURL=data:application/json;base64,${Base64.encode(encoded)}`, awaits = false } = this;
        const label = `Run ${Array.findFirst(String.linesIterator(body), String.hasNonWhitespace).pipe(Option.match({ onNone: () => 'script', onSome: String.trim }))}`;
        const stated = { text: program(`((alert, confirm, prompt) => ${awaits ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`), line: (at: number) => Option.liftPredicate(at - 1, (line) => line > 0) };
        const { code, risks, map, origin } = yield* lower(stated.text, { filename: 'body.ts', targets }).pipe(Effect.mapError((error) => new CompiledScript({ label, program: stated, source: stated }).locate(error)));
        return new CompiledScript({ label, program: stated, source: { text: wrap(code, label, map), line: (at) => Option.flatMap(origin(at - offset), stated.line) }, risks: risks.map(({ kind, line }) => ({ ...RISKS[kind], line: Option.flatMap(origin(line), stated.line) })) });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptEngine };
