import { Toasts } from '@rasm/web-ui/overlays/toasts';
import { Effect, Layer, Schema, Struct } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Command, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const duration = '5 minutes';

const operations = {
    publish: Effect.as(Toasts.add({ label: 'Sheet published', tone: 'success', duration }), 'published'),
    export: Effect.as(Toasts.add({ label: 'Export finished', description: 'Twelve sheets of the courtyard set are in the project folder, each with its own title block and revision table.', duration }), 'exported'),
    rename: Effect.as(Toasts.add({ id: 'rename', label: 'Sheet renamed', duration }), 'renamed'),
    explain: Effect.as(Toasts.add({ id: 'rename', label: 'Sheet renamed', description: 'Every reference to it in the set, its index and the title blocks follows the new name.', duration }), 'explained'),
    replace: Effect.as(Effect.andThen(Toasts.close('rename'), Toasts.add({ id: 'rename', label: 'Sheet renamed', duration })), 'replaced'),
    copy: Effect.as(Toasts.add({ label: 'Link copied', duration: '1500 millis' }), 'copied'),
    upload: Effect.as(Toasts.add({ label: 'Uploading courtyard set', progress: 0.6 }), 'uploading'),
    warn: Effect.as(Toasts.add({ label: 'Connection lost', description: 'Changes stay on this device until it is back.', details: { content: 'GET /sheets/A-102\n504 Gateway Timeout' }, tone: 'danger' }), 'warned'),
    remove: Effect.map(Toasts.ask({ label: 'Sheet removed', actions: [{ label: 'Undo', value: 'restored' }] }), (dismissal) => (dismissal.reason === 'action' ? dismissal.value : dismissal.reason)),
    save: Effect.sleep('200 millis').pipe(Effect.as('saved'), Toasts.track({ running: { label: 'Saving drawing' }, success: () => ({ label: 'Drawing saved' }), failure: () => undefined })),
};

// --- [TYPES] ---------------------------------------------------------------------------

const Operation = Schema.Literals(Struct.keys(operations));
const Message = UiSchema.TaggedEnum({ Pressed: { operation: Operation }, Answered: { answer: Schema.String } });

class RunOperation extends Command.Service<RunOperation>()('toasts/RunOperation', { args: { operation: Operation }, success: Schema.String }) {
    static readonly layer = Layer.unwrap(Effect.map(Effect.context<AtomRegistry.AtomRegistry>(), (context) => this.toLayer(({ operation }) => Effect.provideContext(operations[operation], context))));
}

// --- [FIXTURES] ------------------------------------------------------------------------

const run = (operation: typeof Operation.Type) => Command.map(RunOperation.make({ operation }), (answer) => Message.Answered({ answer }));

const SheetPage = Html.component({ name: 'SheetPage', props: Schema.Struct({ centered: Schema.optionalKey(Schema.Boolean), initialOperations: Schema.optionalKey(Schema.Array(Operation)) }), model: Schema.Struct({ answer: Schema.String }), message: Message }).make({
    init: ($) => $.set({ answer: '' }).run(...($.props.initialOperations ?? []).map(run)),
    update: { Pressed: ($, { operation }) => $.run(run(operation)), Answered: ($, { answer }) => $.set({ answer }) },
    view: (h, { answer }) =>
        h.main.children(
            Operation.literals.map((operation) => h.button.key(operation).attr('type', 'button').on('click', Message.Pressed({ operation })).children(operation)),
            h.output(answer),
            Toasts(h, h.props.centered === true ? { position: { block: 'start', inline: 'center' } } : {}),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.provideMerge(RunOperation.layer, AtomRegistry.layer);

const ToastsCases = Case.make(SheetPage, {
    page: { props: {}, layer },
    stacked: { props: { initialOperations: ['publish', 'export', 'rename'] }, layer },
    centered: { props: { centered: true, initialOperations: ['publish', 'export', 'rename'] }, layer },
    tones: { props: { initialOperations: ['upload', 'warn', 'publish'] }, layer },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToastsCases };
