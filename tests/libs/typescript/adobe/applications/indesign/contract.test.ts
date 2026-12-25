import { runInNewContext } from 'node:vm';
import { host } from '@rasm/extendscript/host-script';
import { ScriptEngine } from '@rasm/extendscript/script-engine';
import { InDesignScript } from '@rasm/indesign/script.node';
import { inDesign } from '@rasm/testing-adobe/contracts/indesign';
import { hostRequire } from '@rasm/testing-adobe/host-require';
import indesign from 'adobe:indesign';
import { Context, Effect, Layer, Predicate, type Record, Schema } from 'effect';
import { FakeInDesign } from '#/fake-indesign';

// --- [FIXTURES] ------------------------------------------------------------------------

const DOCUMENT = '/document[@id=7]';
const engine = new ScriptEngine(InDesignScript.envelope({ host }));

class Scripts extends Context.Service<Scripts>()('@rasm/test-indesign/contract.test/Scripts', {
    make: Effect.gen(function* () {
        const { app } = yield* FakeInDesign;
        const spread = FakeInDesign.domObject('Spread', `${DOCUMENT}/spread[@id=9]`, { id: 9 });
        const page = FakeInDesign.domObject('Page', `${DOCUMENT}/page[@id=11]`, { id: 11, documentOffset: 0, parent: spread });
        const document: object = FakeInDesign.domObject('Document', DOCUMENT, { id: 7, equals: (other: unknown) => other === document, pages: { itemByID: () => page } });
        const resolved: Record.ReadonlyRecord<string, object> = { [DOCUMENT]: document };
        const { doScript } = app;
        Object.assign(app, { documents: { everyItem: () => ({ id: [7] }), itemByID: (id: number) => (id === 7 ? document : { isValid: false }) }, doScript: (body: unknown, _language: unknown, given: readonly string[] = []) => (Predicate.isFunction(body) ? doScript(body) : resolved[`${given[0]}`]) });
        return {
            run: Effect.fnUntraced(function* (code: string) {
                const compiled = yield* engine.compile(`return (${code})();`);
                const reply = yield* Effect.callback<string>((resume) => {
                    const script = { setResult: (answer: string) => resume(Effect.succeed(answer)) };
                    runInNewContext(compiled.source.text, { require: hostRequire({ uxp: { script }, indesign: Object.assign(Object.create(indesign), { app }) }) });
                });
                return yield* compiled.decode(Schema.Json)(reply);
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [TESTS] ---------------------------------------------------------------------------

inDesign.onDouble(Scripts.layer.pipe(Layer.provide(FakeInDesign.layer)), { execute: (code) => Scripts.use(({ run }) => run(code)), state: Effect.succeed({ document: 7, page: 11 }) });
