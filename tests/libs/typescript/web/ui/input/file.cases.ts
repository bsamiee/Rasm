import { InputFile } from '@rasm/web-ui/input/file';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Set: { files: Schema.Array(InputFile.Item) }, Retried: { id: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Drawings = Html.component({ name: 'Drawings', props: Schema.Struct({ multiple: Schema.Boolean }), model: Schema.Struct({ files: Schema.Array(InputFile.Item), retriedNames: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ files: [{ id: 'server-1', name: 'plan.pdf', type: 'application/pdf', size: 2_400_000 }], retriedNames: [] }),
    update: { Set: ($, { files }) => $.evolve({ files }), Retried: ($, { id }) => $.evolve({ retriedNames: [...$.model.retriedNames, id] }) },
    view: (h, { files, retriedNames }) =>
        h.main.children(
            InputFile(h, {
                label: 'Drawings',
                value: files,
                accept: ['application/pdf', 'image/*'],
                multiple: h.props.multiple,
                maximumSize: '3 MB',
                maximumCount: 3,
                status: ({ id }) => (id === 'server-1' && !retriedNames.includes(id) ? { failed: 'The connection dropped' } : { progress: 0.4 }),
                onRetry: ({ id }) => Message.Retried({ id }),
                onUpdate: (items) => Message.Set({ files: items }),
            }),
            h.output.attr('aria-label', 'Files').children(files.map(({ name }) => name).join(' ')),
            h.output.attr('aria-label', 'Retried').children(retriedNames.join(' ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FileCases = Case.make(Drawings, { several: { props: { multiple: true } }, one: { props: { multiple: false } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FileCases };
