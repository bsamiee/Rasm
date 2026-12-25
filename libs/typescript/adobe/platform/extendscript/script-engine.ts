import { Array, Data, Effect, Function, Option, type Record, String } from 'effect';
import { CompiledScript } from '#/compiled-script';
import { lower } from '#/lower';

// --- [TYPES] ---------------------------------------------------------------------------

class ScriptEngine extends Data.Class<{ readonly targets: Record.ReadonlyRecord<string, string>; readonly offset: number; readonly program?: ((body: string) => string) | undefined; readonly wrap: (lowered: string, label: string, map: string) => string; readonly awaits?: boolean | undefined }> {
    readonly compile = Effect.fn('ScriptEngine.compile')(function* (this: ScriptEngine, body: string) {
        const { targets, offset, program = Function.identity, wrap, awaits = false } = this;
        const label = `Run ${Array.findFirst(String.linesIterator(body), String.hasNonWhitespace).pipe(Option.match({ onNone: () => 'script', onSome: String.trim }))}`;
        const stated = { text: program(`((alert, confirm, prompt) => ${awaits ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`), line: (at: number) => Option.liftPredicate(at - 1, (line) => line > 0) };
        const { code, map, origin } = yield* lower(stated.text, { filename: 'body.ts', targets }).pipe(Effect.mapError((error) => new CompiledScript({ label, program: stated, source: stated }).locate(error)));
        return new CompiledScript({ label, program: stated, source: { text: wrap(code, label, map), line: (at) => Option.flatMap(origin(at - offset), stated.line) } });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptEngine };
