import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { CodeLine } from '#/code/line';

// --- [TYPES] ---------------------------------------------------------------------------

const Selection = Schema.Struct({ ranges: Schema.NonEmptyArray(Schema.Struct({ start: Schema.Natural, end: Schema.Natural })), line: Schema.Natural, column: Schema.Natural });

const EditorProps = Object.assign(
    Schema.Struct({
        label: Schema.String,
        value: Schema.String,
        name: Schema.optionalKey(Schema.String),
        description: Schema.optionalKey(Schema.String),
        language: Schema.optionalKey(Schema.String),
        documentId: Schema.optionalKey(Schema.String),
        paneId: Schema.optionalKey(Schema.String),
        marks: Schema.optionalKey(Schema.Array(CodeLine.Mark)),
        savedValue: Schema.optionalKey(Schema.String),
        breakpoints: Schema.optionalKey(Schema.Array(Schema.Natural)),
        content: Schema.optionalKey(Schema.Literals(['code', 'prose'])),
        tabKey: Schema.optionalKey(Schema.Literals(['indent', 'moveFocus'])),
        indentUnit: Schema.optionalKey(Schema.Union([Schema.Literal('tab'), Schema.Natural])),
        rows: Schema.optionalKey(Schema.Struct({ minimum: Schema.Natural, maximum: Schema.optionalKey(Schema.Natural) })),
        lineNumbers: Schema.optionalKey(Schema.Boolean),
        lineWrapping: Schema.optionalKey(Schema.Boolean),
        placeholder: Schema.optionalKey(Schema.String),
        disabled: Schema.optionalKey(Schema.Boolean),
        invalid: Schema.optionalKey(Schema.Boolean),
    }),
    { Selection, Event: UiSchema.TaggedEnum({ Mounted: {}, Updated: { value: Schema.String }, SelectionChanged: { selection: Selection }, BreakpointsChanged: { breakpoints: Schema.Array(Schema.Natural) }, LinkOpened: { url: Schema.String }, Submitted: {}, FocusChanged: { focused: Schema.Boolean } }) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorProps };
