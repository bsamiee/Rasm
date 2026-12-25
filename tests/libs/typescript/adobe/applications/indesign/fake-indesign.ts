import { layer } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/application';
import { UxpPlugin } from '@rasm/uxp/plugin';
import indesign, { type InDesignDOMObject } from 'adobe:indesign';
import { Context, Effect, Layer, Option, Predicate } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const PLUGIN = UxpPlugin.of({ id: 'proof', host: { app: 'ID' }, requiredPermissions: {} });

// --- [TYPES] ---------------------------------------------------------------------------

class FakeInDesign extends Context.Service<FakeInDesign>()('@rasm/test-indesign/fake-indesign/FakeInDesign', {
    make: Effect.sync(() => ({
        app: {
            scriptPreferences: { userInteractionLevel: indesign.UserInteractionLevels.INTERACT_WITH_ALL },
            documents: { everyItem: () => ({ id: new Array<number>(), getElements: () => new Array<unknown>() }) },
            windows: { length: 0 },
            translateKeyString: () => 'Manual',
            doScript: (body: unknown): unknown => (Predicate.isFunction(body) ? Reflect.apply(body, undefined, []) : undefined),
        },
    })),
}) {
    static readonly domObject = <T extends object>(kind: string, specifier: string, properties: T) =>
        Option.liftPredicate(Object.assign(properties, { constructorName: kind, toSpecifier: () => specifier }, Predicate.hasProperty(properties, 'isValid') ? {} : { isValid: true }), (value): value is T & InDesignDOMObject<unknown> => InDesign.is.Object(value)).pipe(Option.getOrThrow);
    static readonly collection = <T>(items: readonly T[]) => ({ length: items.length, everyItem: () => ({ getElements: () => [...items] }), item: (index: number) => items[index], firstItem: () => items[0] });
    static readonly layer = Layer.effect(this, this.make);
    static readonly suite = layer(Layer.effect(InDesign, InDesign.make.pipe(Effect.zipWith(this, (host, { app }) => Object.assign(host, { app })))).pipe(Layer.provideMerge(this.layer), Layer.provide(Layer.succeed(UxpPlugin, PLUGIN))), { buildPerTest: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeInDesign };
