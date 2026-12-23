import { InDesign } from '@rasm/indesign/scripting/application';
import indesign, { type InDesignDOMObject } from 'adobe:indesign';
import { Context, Effect, Layer, Option, Predicate } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class FakeInDesign extends Context.Service<FakeInDesign>()('@rasm/test-indesign/fake-indesign/FakeInDesign', {
    make: Effect.sync(() => ({
        app: {
            scriptPreferences: { userInteractionLevel: indesign.UserInteractionLevels.INTERACT_WITH_ALL },
            documents: { everyItem: () => ({ id: new Array<number>() }) },
            translateKeyString: () => 'Manual',
            doScript: (body: unknown): unknown => (Predicate.isFunction(body) ? Reflect.apply(body, undefined, []) : undefined),
        },
    })),
}) {
    static readonly domObject = <T extends object>(kind: string, specifier: string, properties: T) =>
        Option.liftPredicate(Object.assign(properties, { constructorName: kind, toSpecifier: () => specifier }, Predicate.hasProperty(properties, 'isValid') ? {} : { isValid: true }), (value): value is T & InDesignDOMObject<unknown> => InDesign.domObject(value)).pipe(Option.getOrThrow);
    static readonly collection = <T>(items: readonly T[]) => ({ length: items.length, everyItem: () => ({ getElements: () => [...items] }), item: (index: number) => items[index] });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const inDesignTestLayer = Layer.effect(InDesign, InDesign.make.pipe(Effect.zipWith(FakeInDesign, (host, { app }) => Object.assign(host, { app })))).pipe(Layer.provideMerge(Layer.effect(FakeInDesign, FakeInDesign.make)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeInDesign, inDesignTestLayer };
