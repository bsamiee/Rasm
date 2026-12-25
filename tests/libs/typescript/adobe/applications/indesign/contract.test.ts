import { runInNewContext } from 'node:vm';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { InDesignScript } from '@rasm/indesign/script.node';
import { inDesign } from '@rasm/testing-adobe/contracts/indesign';
import { hostRequire } from '@rasm/testing-adobe/host-require';
import indesign from 'adobe:indesign';
import { Context, Effect, Layer, Option, Predicate, type Record, Schema } from 'effect';
import { FakeInDesign } from '#/fake-indesign';

// --- [FIXTURES] ------------------------------------------------------------------------

const DOCUMENT = '/document[@id=7]';
const decode = ExtendScript.decode(Schema.Struct({ result: Schema.Json }), 'InDesign double');

class Scripts extends Context.Service<Scripts>()('@rasm/test-indesign/contract.test/Scripts', {
    make: Effect.gen(function* () {
        const { app } = yield* FakeInDesign;
        const host = yield* Effect.promise(() => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'));
        const spread = FakeInDesign.domObject('Spread', `${DOCUMENT}/spread[@id=9]`, { id: 9 });
        const page = FakeInDesign.domObject('Page', `${DOCUMENT}/page[@id=11]`, { id: 11, documentOffset: 0, parent: spread });
        const document: object = FakeInDesign.domObject('Document', DOCUMENT, { id: 7, equals: (other: unknown) => other === document, pages: { itemByID: () => page } });
        const resolved: Record.ReadonlyRecord<string, object> = { [DOCUMENT]: document };
        const { doScript } = app;
        Object.assign(app, { documents: { everyItem: () => ({ id: [7] }), itemByID: (id: number) => (id === 7 ? document : { isValid: false }) }, doScript: (body: unknown, _language: unknown, given: readonly string[] = []) => (Predicate.isFunction(body) ? doScript(body) : resolved[`${given[0]}`]) });
        const { wrap } = InDesignScript.envelope({ host });
        return {
            run: (code: string, label: string) =>
                Effect.callback<string>((resume) => {
                    const script = { setResult: (reply: string) => resume(Effect.succeed(reply)) };
                    runInNewContext(wrap(code, label), { require: hostRequire({ uxp: { script }, indesign: Object.assign(Object.create(indesign), { app }) }) });
                }).pipe(
                    Effect.flatMap(decode),
                    Effect.map(({ result }) => Option.some(result)),
                ),
        };
    }),
}) {}

// --- [TESTS] ---------------------------------------------------------------------------

inDesign.onDouble(Layer.effect(Scripts, Scripts.make).pipe(Layer.provide(Layer.effect(FakeInDesign, FakeInDesign.make))), { execute: (code, label) => Scripts.use(({ run }) => run(code, label)), state: Effect.succeed({ document: 7, page: 11 }) });
