import { CodeEditor } from '@rasm/web-ui/code/editor';
import { Function, Layer, Match, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';
import { codeLayer } from '#/code/layer';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Edited: { text: Schema.String }, Selected: { caret: Schema.String }, Toggled: {}, Replaced: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const EditedText = Html.component({
    name: 'EditedText',
    props: Schema.Struct({ text: Schema.String, language: Schema.String, content: Schema.Literals(['code', 'prose']), panes: Schema.Array(Schema.String), accepts: Schema.optionalKey(Schema.Natural), savedValue: Schema.optionalKey(Schema.String) }),
    model: Schema.Struct({ text: Schema.String, caret: Schema.String, isShown: Schema.Boolean }),
    message: Message,
}).make({
    init: ({ props: { text } }) => ({ text, caret: '', isShown: true }),
    update: { Edited: ($, { text }) => (text.length > ($.props.accepts ?? Number.POSITIVE_INFINITY) ? $.model : $.evolve({ text })), Selected: ($, { caret }) => $.evolve({ caret }), Toggled: ($) => $.evolve({ isShown: !$.model.isShown }), Replaced: ($) => $.evolve({ text: `${$.model.text}\nlet given = 1;` }) },
    view: (h, { text, caret, isShown }) =>
        h.div.children(
            isShown
                ? h.props.panes.map((pane) =>
                      CodeEditor(h, {
                          key: pane,
                          props: { ...Struct.pick(h.props, ['language', 'content', 'savedValue']), label: pane, documentId: 'text', paneId: pane, value: text },
                          onEmit: (event) =>
                              Match.value(event).pipe(
                                  Match.tag('Updated', ({ value }) => Message.Edited({ text: value })),
                                  Match.tag(
                                      'SelectionChanged',
                                      ({
                                          selection: {
                                              line,
                                              column,
                                              ranges: [{ end }],
                                          },
                                      }) => Message.Selected({ caret: `${line}:${column}, ${end}` }),
                                  ),
                                  Match.orElse(Function.constUndefined),
                              ),
                      }),
                  )
                : undefined,
            h.button.on('click', Message.Toggled()).children('Toggle'),
            h.button.on('click', Message.Replaced()).children('Give'),
            h.output.attr('aria-label', 'Text').children(text),
            h.output.attr('aria-label', 'Caret').children(caret),
        ),
});

const editing = Layer.merge(codeLayer, CodeEditor.layer({ languages: { markdown: () => import('@codemirror/lang-markdown').then(({ markdown }) => markdown()) } }));

const code = 'const a = 1;\nconst b = {\n    c: a,\n};';

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorCases = Case.make(EditedText, {
    code: { props: { text: code, language: 'typescript', content: 'code', panes: ['Left'], savedValue: 'const a = 1;\nconst b = {\n};' }, layer: editing },
    panes: { props: { text: code, language: 'typescript', content: 'code', panes: ['Left', 'Right'] }, layer: editing },
    windows: { props: { text: 'let a;\r\nlet b;', language: 'typescript', content: 'code', panes: ['Left'] }, layer: editing },
    prose: { props: { text: '- one', language: 'markdown', content: 'prose', panes: ['Left'] }, layer: editing },
    limited: { props: { text: 'abc', language: '', content: 'prose', panes: ['Left'], accepts: 5 }, layer: editing },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorCases };
