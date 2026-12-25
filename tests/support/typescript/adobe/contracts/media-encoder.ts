import { Schema } from 'effect';
import { HostContract } from '#/host-contract';

// --- [TYPES] ---------------------------------------------------------------------------

interface Preset {
    readonly getID: () => string;
    readonly getFormatName: () => string;
}
declare const resolve: (specifier: string) => Preset;

// --- [FIXTURES] ------------------------------------------------------------------------

const mediaEncoderContract = new HostContract({
    application: 'AME',
    module: 'mediaencoder',
    state: Schema.Struct({ format: Schema.String }),
    open: ({
        PresetManager,
    }: {
        readonly PresetManager: { readonly getFormatNameList: () => readonly string[]; readonly getPresetsForFormat: (format: string) => readonly Preset[] };
        readonly ProgressCategoryContainer: { readonly getContainer: () => { readonly getAllProgressCategories: () => ArrayLike<unknown> } };
        readonly RenderQueue: { readonly ENCODE_COMPLETE_EVENT: string; readonly getInstance: () => { readonly subscribeToEvent: (name: string) => boolean }; readonly getJob: (id: string) => unknown };
    }) => ({ format: PresetManager.getFormatNameList()[0] ?? '' }),
    close: () => undefined,
    cases: [
        { name: 'lists the presets of a format its own list names, each stating that format', run: ({ PresetManager }, { format }) => [...new Set(PresetManager.getPresetsForFormat(format).map((preset) => preset.getFormatName()))], expected: ({ format }) => [format] },
        { name: 'resolves the first preset by index over every format', run: ({ PresetManager }, { format }) => resolve('/preset[0]').getID() === PresetManager.getPresetsForFormat(format)[0]?.getID(), expected: () => true },
        { name: 'answers true to a subscription of the render queue to an event it declares', run: ({ RenderQueue }) => RenderQueue.getInstance().subscribeToEvent(RenderQueue.ENCODE_COMPLETE_EVENT), expected: () => true },
        { name: 'holds progress categories in a collection of a whole length', run: ({ ProgressCategoryContainer }) => Number.isInteger(ProgressCategoryContainer.getContainer().getAllProgressCategories().length), expected: () => true },
        { name: 'answers no job for an id no batch holds', run: ({ RenderQueue }) => RenderQueue.getJob('no such job') ?? null, expected: () => null },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { mediaEncoderContract };
