import { Toasts } from '@rasm/web-ui/overlays/toasts';
import { Effect, Layer, Schema, Struct } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Command, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const duration = '5 minutes';

const works = {
    publish: Effect.as(Toasts.add({ label: 'Sheet published', tone: 'success', duration }), 'published'),
    export: Effect.as(Toasts.add({ label: 'Export finished', description: 'Twelve sheets of the courtyard set are in the project folder, each with its own title block and revision table.', duration }), 'exported'),
    rename: Effect.as(Toasts.add({ id: 'rename', label: 'Sheet renamed', duration }), 'renamed'),
    explain: Effect.as(Toasts.add({ id: 'rename', label: 'Sheet renamed', description: 'Every reference to it in the set, its index and the title blocks follows the new name.', duration }), 'explained'),
    replace: Effect.as(Effect.andThen(Toasts.close('rename'), Toasts.add({ id: 'rename', label: 'Sheet renamed', duration })), 'replaced'),
    copy: Effect.as(Toasts.add({ label: 'Link copied', duration: '1500 millis' }), 'copied'),
    upload: Effect.as(Toasts.add({ label: 'Uploading courtyard set', progress: 0.6 }), 'uploading'),
    warn: Effect.as(Toasts.add({ label: 'Connection lost', description: 'Changes stay on this device until it is back.', details: 'GET /sheets/A-102\n504 Gateway Timeout', tone: 'danger' }), 'warned'),
    remove: Effect.map(Toasts.ask({ label: 'Sheet removed', actions: [{ label: 'Undo', value: 'restored' }] }), (ending) => (ending.by === 'action' ? ending.value : ending.by)),
    save: Effect.sleep('200 millis').pipe(Effect.as('saved'), Toasts.track({ running: { label: 'Saving drawing' }, success: () => ({ label: 'Drawing saved' }), failure: () => undefined })),
};

const Work = Schema.Literals(Struct.keys(works));

class RunWork extends Command.Service<RunWork>()('toasts/RunWork', { args: { work: Work }, success: Schema.String }) {
    static readonly layer = Layer.unwrap(Effect.map(Effect.context<AtomRegistry.AtomRegistry>(), (context) => this.toLayer(({ work }) => Effect.provideContext(works[work], context))));
}

const Message = UiSchema.TaggedEnum({ Pressed: { work: Work }, Answered: { answer: Schema.String } });

const run = (work: typeof Work.Type) => Command.map(RunWork.make({ work }), (answer) => Message.Answered({ answer }));

const SheetPage = Html.component({ name: 'SheetPage', props: Schema.Struct({ centered: Schema.optionalKey(Schema.Boolean), opening: Schema.optionalKey(Schema.Array(Work)) }), model: Schema.Struct({ answer: Schema.String }), message: Message }).make({
    init: ($) => $.set({ answer: '' }).run(...($.props.opening ?? []).map(run)),
    update: { Pressed: ($, { work }) => $.run(run(work)), Answered: ($, { answer }) => $.set({ answer }) },
    view: (h, { answer }) =>
        h.main.children(
            Work.literals.map((work) => h.button.key(work).attr('type', 'button').on('click', Message.Pressed({ work })).children(work)),
            h.output(answer),
            Toasts(h, h.props.centered === true ? { place: { block: 'start', inline: 'center' } } : {}),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.provideMerge(RunWork.layer, AtomRegistry.layer);

const ToastsCases = Case.make(SheetPage, { page: { props: {}, layer }, stacked: { props: { opening: ['publish', 'export', 'rename'] }, layer }, centered: { props: { centered: true, opening: ['publish', 'export', 'rename'] }, layer }, tones: { props: { opening: ['upload', 'warn', 'publish'] }, layer } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToastsCases };
