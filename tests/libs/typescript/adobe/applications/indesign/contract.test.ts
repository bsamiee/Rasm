import { runInNewContext } from 'node:vm';
import { InDesignProduct } from '@rasm/indesign/product.node';
import { inDesignContract } from '@rasm/testing-adobe/contracts/indesign';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import indesign from 'adobe:indesign';
import { Context, Effect, Layer, Predicate, Record, Schema } from 'effect';
import { FakeInDesign } from '#/fake-indesign';

// --- [FIXTURES] ------------------------------------------------------------------------

const DOCUMENT = '/document[@id=7]';

class FakeDoScript extends Context.Service<FakeDoScript>()('@rasm/test-indesign/contract.test/FakeDoScript', {
    make: Effect.gen(function* () {
        const { app } = yield* FakeInDesign;
        const listeners = new Set<string>();
        const frames = new Set<{ readonly contents: string; readonly layer: { readonly locked: boolean } }>();
        const preferences = { findGrepPreferences: { findWhat: '' }, changeGrepPreferences: { changeTo: '' }, findChangeGrepOptions: { includeLockedLayersForFind: false } };
        const search = (withLocked: boolean) => [...frames].filter(({ contents, layer }) => contents.includes(preferences.findGrepPreferences.findWhat) && (withLocked || !layer.locked));
        const spread = FakeInDesign.domObject('Spread', `${DOCUMENT}/spread[@id=9]`, { id: 9 });
        const page = FakeInDesign.domObject('Page', `${DOCUMENT}/page[@id=11]`, {
            id: 11,
            documentOffset: 0,
            parent: spread,
            textFrames: {
                add: (layer: { readonly locked: boolean }) => {
                    const frame = {
                        layer,
                        text: '',
                        geometricBounds: [0, 0, 10, 10],
                        get contents() {
                            return this.geometricBounds.some((edge) => edge > 10) ? this.text : '';
                        },
                        set contents(text) {
                            this.text = text;
                        },
                    };
                    frames.add(frame);
                    return frame;
                },
            },
        });
        const document = FakeInDesign.domObject('Document', DOCUMENT, {
            id: 7,
            label: '',
            equals: (other: unknown): boolean => Predicate.hasProperty(other, 'id') && other.id === 7,
            pages: { itemByID: () => page },
            layers: { add: () => ({ locked: false }) },
            eventListeners: { add: (_type: string, _listener: unknown, _captures: boolean, { name }: { readonly name: string }) => listeners.add(name), itemByName: (name: string) => ({ isValid: listeners.has(name), remove: () => listeners.delete(name) }) },
            findGrep: () => search(preferences.findChangeGrepOptions.includeLockedLayersForFind),
            changeGrep: () => {
                search(preferences.findChangeGrepOptions.includeLockedLayersForFind).forEach((frame) => {
                    Object.assign(frame, { contents: frame.contents.replaceAll(preferences.findGrepPreferences.findWhat, preferences.changeGrepPreferences.changeTo) });
                });
            },
        });
        const resolved: Record.ReadonlyRecord<string, object> = { [DOCUMENT]: document };
        const { doScript } = app;
        const runStep = (step: unknown) => {
            const { label } = document;
            try {
                return doScript(step);
            } catch (error) {
                Object.assign(document, { label });
                throw error;
            }
        };
        Object.assign(app, { documents: { everyItem: () => ({ id: [7] }), itemByID: (id: number) => (id === 7 ? document : { isValid: false }) }, doScript: (body: unknown, _language: unknown, given: readonly string[] = []) => (Predicate.isFunction(body) ? runStep(body) : resolved[`${given[0]}`]) });
        Object.defineProperties(
            app,
            Record.map(preferences, (values) => {
                const cleared = { ...values };
                return {
                    get: () => values,
                    set: () => {
                        Object.assign(values, cleared);
                    },
                };
            }),
        );
        return {
            run: Effect.fnUntraced(function* (code: string) {
                const compiled = yield* InDesignProduct.script.compiler.compile(`return (${code})();`);
                const reply = yield* Effect.callback<string>((resume) => {
                    const script = { setResult: (answer: string) => resume(Effect.succeed(answer)) };
                    runInNewContext(compiled.source.text, { require: fakeRequire({ uxp: { script }, indesign: Object.assign(Object.create(indesign), { app }) }) });
                });
                return yield* compiled.decode(Schema.Json)(reply);
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [TESTS] ---------------------------------------------------------------------------

inDesignContract.onFake(FakeDoScript.layer.pipe(Layer.provide(FakeInDesign.layer)), { execute: (code) => FakeDoScript.use(({ run }) => run(code)), state: Effect.succeed({ document: 7, page: 11 }) });
