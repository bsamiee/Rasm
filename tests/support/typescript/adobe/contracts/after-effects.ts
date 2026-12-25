import { Schema } from 'effect';
import { HostContract } from '#/host-contract';

// --- [TYPES] ---------------------------------------------------------------------------

interface Composition {
    readonly id: number;
    readonly layers: ArrayLike<{ readonly id: number }> & { readonly addNull: () => { readonly id: number } };
    readonly remove: () => void;
}
declare const resolve: (specifier: string) => { readonly id: number };

// --- [FIXTURES] ------------------------------------------------------------------------

const afterEffectsContract = new HostContract({
    application: 'AEFT',
    module: 'aftereffects',
    state: Schema.Struct({ composition: Schema.Int, layer: Schema.Int }),
    open: ({
        app,
    }: {
        readonly app: {
            readonly project: {
                readonly items: { readonly addComp: (name: string, width: number, height: number, pixelAspect: number, duration: number, frameRate: number) => Composition };
                readonly itemByID: (id: number) => Composition;
                readonly layerByID: (id: number) => { readonly containingComp: Composition };
                readonly toolType: number;
            };
        };
        readonly ToolType: Readonly<Record<string, number>>;
    }) => {
        const composition = app.project.items.addComp('Contract', 64, 48, 1, 1, 24);
        return { composition: composition.id, layer: composition.layers.addNull().id };
    },
    close: ({ app }, { composition }) => {
        app.project.itemByID(composition).remove();
    },
    cases: [
        { name: 'answers a composition by its id, its constructor naming its class', run: ({ app }, { composition }) => app.project.itemByID(composition).constructor.name, expected: () => 'CompItem' },
        { name: 'holds the first layer of a composition at index 1', run: ({ app }, { composition }) => app.project.itemByID(composition).layers[1]?.id, expected: ({ layer }) => layer },
        { name: 'finds a layer by its id in the composition holding it', run: ({ app }, { layer }) => app.project.layerByID(layer).containingComp.id, expected: ({ composition }) => composition },
        { name: 'states the active tool as one of its numbered tool types', run: ({ app, ToolType }) => Object.values(ToolType).includes(app.project.toolType), expected: () => true },
        { name: 'resolves a layer by a zero-based index inside its composition', run: (_, { composition }) => resolve(`/project/item[@id=${composition}]/layer[0]`).id, expected: ({ layer }) => layer },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterEffectsContract };
