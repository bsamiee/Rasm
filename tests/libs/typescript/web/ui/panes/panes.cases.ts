import { UndoHistory } from '@rasm/web-interaction/undo-history';
import { Localized } from '@rasm/web-ui/localized';
import { SplitView } from '@rasm/web-ui/panes/split-view';
import { Workbench } from '@rasm/web-ui/panes/workbench';
import { WorkbenchLayout } from '@rasm/web-ui/panes/workbench-layout';
import { Part } from '@rasm/web-ui/part';
import { Array, Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const reads = { ...Localized.reads } as const;

const defaultLayout = ['plan', 'section', 'detail'].reduce((layout, path) => layout.open(path), WorkbenchLayout.fromSizes({ files: 1, editor: 3 }, ['files']));
const savedLayout = Array.makeBy(12, (index) => `sheet ${index + 1}`).reduce((layout, path) => layout.open(path), WorkbenchLayout.fromSizes({ files: 1, editor: 3 }, ['files']));

// --- [TYPES] ---------------------------------------------------------------------------

const Commit = Schema.Struct({ step: Schema.optional(Schema.Struct({ kind: Schema.String, time: Schema.Finite })) });

const Message = UiSchema.TaggedEnum({ Arranged: { layout: WorkbenchLayout, commit: Schema.UndefinedOr(Commit) }, Closing: { id: Schema.String }, Undone: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Editor = Html.component({ name: 'Editor', props: Schema.Struct({ width: Schema.Finite, layout: Schema.optional(WorkbenchLayout) }), model: Schema.Struct({ history: UndoHistory.of(WorkbenchLayout) }), message: Message, reads }).make({
    init: ({ props: { layout = defaultLayout } }) => ({ history: UndoHistory.start(layout) }),
    update: {
        Arranged: ($, { layout, commit }) => $.evolve({ history: commit === undefined ? UndoHistory.replace($.model.history, layout) : UndoHistory.commit($.model.history, layout, commit) }),
        Closing: ($, { id }) => $.evolve({ history: UndoHistory.replace($.model.history, $.model.history.present.closeTab(id)) }),
        Undone: ($) => $.evolve({ history: UndoHistory.undo($.model.history, WorkbenchLayout.restore) }),
    },
    view: (h, { history: { present } }) => {
        const options = {
            layout: present,
            onLayout: (layout: WorkbenchLayout, commit?: typeof Commit.Type) => Message.Arranged({ layout, commit }),
            onClose: (id: string) => Message.Closing({ id }),
            panes: { files: { title: 'Files', minimum: 120, collapsible: true, content: () => h.button.children('New file') } },
            tab: (path: string) => ({ title: path, dirty: path === 'section', content: () => h.textarea.attr('aria-label', `Text of ${path}`).style({ inlineSize: '100%', blockSize: '100%' }) }),
            defaultLayout,
        };
        return h.div.children(
            h.div.style({ inlineSize: `${h.props.width}px`, blockSize: '300px' }).children(Workbench(h, options)),
            Workbench.actions(h, options).map(({ id, label, disabled, message }) =>
                Part(h.button, 'button')
                    .key(id)
                    .disabled(disabled)
                    .on('click', () => message)
                    .children(label),
            ),
            h.button.on('click', Message.Undone()).children('Undo'),
            h.output.attr('aria-label', 'Tabs').children(
                Record.toEntries(present.groups)
                    .map(([pane, { tabs }]) => `${pane}: ${tabs.map(({ id }) => id).join(' ')}`)
                    .join(', '),
            ),
        );
    },
});

const Sheet = Html.component({ name: 'Sheet', props: Schema.Struct({ width: Schema.Finite }), model: Schema.Null, message: Schema.Never, reads }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div.style({ inlineSize: `${h.props.width}px`, blockSize: '200px' }).children(
            SplitView(h, {
                label: 'Drawing',
                panes: [
                    { id: 'layers', title: 'Layers', size: 1, minimum: 80, collapsible: true, content: () => h.p('Layers') },
                    { id: 'canvas', title: 'Canvas', size: 3, minimum: 160, content: () => h.p('Canvas') },
                    { id: 'facts', title: 'Facts', size: 1, minimum: 80, collapsible: true, content: () => h.p.style({ blockSize: '600px', flex: 'none', margin: '0' }).children('Facts') },
                ],
            }),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PanesCases = { ...Case.make(Editor, { workbench: { props: { width: 800 } }, saved: { props: { width: 480, layout: savedLayout } } } as const), ...Case.make(Sheet, { split: { props: { width: 500 } }, phone: { props: { width: 240 } } } as const) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanesCases };
