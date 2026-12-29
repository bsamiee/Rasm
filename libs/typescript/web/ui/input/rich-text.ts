import { translate } from '@rasm/intl/translate';
import { Array, Effect, MutableRef, Option, Predicate, Queue, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, Markdown } from 'effect/ui/html';
import { Toolbar } from 'effect/ui/kit';
import { Bold, Code, Heading, Italic, List, ListOrdered, Quote, RemoveFormatting, Strikethrough, Underline } from 'lucide';
import { baseKeymap, lift, setBlockType, toggleMark, wrapIn } from 'prosemirror-commands';
import { history, redo, undo } from 'prosemirror-history';
import { inputRules, textblockTypeInputRule, undoInputRule, wrappingInputRule } from 'prosemirror-inputrules';
import { keymap } from 'prosemirror-keymap';
import type { Mark, Node } from 'prosemirror-model';
import { liftListItem, sinkListItem, splitListItem, wrapInList } from 'prosemirror-schema-list';
import { type Command, EditorState, type Transaction } from 'prosemirror-state';
import { Decoration, DecorationSet, EditorView } from 'prosemirror-view';
import { Icon } from '#/display/icon';
import { InputField } from '#/input/field';
import { RichTextDocument } from '#/input/rich-text-document';
import type { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { formatting: 'Formatting', bold: 'Bold', italic: 'Italic', underline: 'Underline', strikethrough: 'Strikethrough', code: 'Inline code', heading: 'Heading', bullets: 'Bulleted list', numbers: 'Numbered list', quote: 'Quote', clear: 'Clear formatting' },
    {
        ar: { formatting: 'التنسيق', bold: 'غامق', italic: 'مائل', underline: 'تسطير', strikethrough: 'يتوسطه خط', code: 'رمز مضمن', heading: 'عنوان', bullets: 'قائمة نقطية', numbers: 'قائمة مرقمة', quote: 'اقتباس', clear: 'مسح التنسيق' },
        fa: { formatting: 'قالب‌بندی', bold: 'پررنگ', italic: 'کج', underline: 'زیرخط', strikethrough: 'خط‌خورده', code: 'کد درون‌خطی', heading: 'سرتیتر', bullets: 'فهرست نشانه‌دار', numbers: 'فهرست شماره‌دار', quote: 'نقل‌قول', clear: 'پاک کردن قالب‌بندی' },
    },
);

const { nodes, marks } = RichTextDocument.schema;

// --- [FORMATS] -------------------------------------------------------------------------

const markButton = (icon: typeof Bold, shortcut: string, mark: Mark) => ({ icon, shortcut, mark, run: toggleMark(mark.type, mark.attrs, { removeWhenPresent: false, includeWhitespace: true }) });

const inline = {
    bold: markButton(Bold, 'Mod-b', marks.Strong.create()),
    italic: markButton(Italic, 'Mod-i', marks.Emphasis.create()),
    underline: markButton(Underline, 'Mod-u', marks.InlineIsland.create()),
    strikethrough: markButton(Strikethrough, 'Mod-Shift-x', marks.Strikethrough.create()),
    code: markButton(Code, 'Mod-e', marks.InlineCode.create()),
};

const ancestor = ({ selection: { $from } }: EditorState, accepts: (node: Node) => boolean) => Array.findLast(Array.range(0, $from.depth), (depth) => accepts($from.node(depth)));

const blockButton = (icon: typeof Heading, type: Node['type'], apply: Command, remove: Command, shortcut?: string) => {
    const active = (state: EditorState) => Option.isSome(ancestor(state, (node) => node.type === type));
    const run: Command = (state, dispatch, view) => (active(state) ? remove : apply)(state, dispatch, view);
    return { icon, shortcut, active, run };
};

const listButton = (icon: typeof List, shortcut: string, isOrdered: boolean) => {
    const wrap = wrapInList(nodes.List, { isOrdered });
    const unwrap = liftListItem(nodes.ListItem);
    const matches = (node: Node) => node.type === nodes.List && node.attrs['isOrdered'] === isOrdered;
    const run: Command = (state, dispatch, view) =>
        Option.match(
            ancestor(state, (node) => node.type === nodes.List),
            {
                onNone: () => wrap(state, dispatch, view),
                onSome: (depth) => {
                    const { $from } = state.selection;
                    const change = () => {
                        dispatch?.(state.tr.setNodeMarkup($from.before(depth), null, { isOrdered, startNumber: null }));
                        return true;
                    };
                    return matches($from.node(depth)) ? unwrap(state, dispatch, view) : change();
                },
            },
        );
    return { icon, shortcut, run, active: (state: EditorState) => Option.isSome(ancestor(state, matches)) };
};

const blocks = { heading: blockButton(Heading, nodes.Heading, setBlockType(nodes.Heading), setBlockType(nodes.Paragraph)), bullets: listButton(List, 'Mod-Shift-8', false), numbers: listButton(ListOrdered, 'Mod-Shift-7', true), quote: blockButton(Quote, nodes.Blockquote, wrapIn(nodes.Blockquote), lift, 'Mod-Shift-9') };

const clear: Command = (state, dispatch) => {
    const { from, to } = state.selection;
    dispatch?.(Record.values(inline).reduce((transaction, { mark }) => transaction.removeMark(from, to, mark).removeStoredMark(mark), state.tr));
    return true;
};

const buttons = { ...inline, ...blocks, clear: { icon: RemoveFormatting, shortcut: 'Mod-\\', run: clear } };

const textNodes = (children: readonly Node[]): readonly Node[] => children.flatMap((child) => (child.isText ? [child] : textNodes(child.children)));

const getActiveFormats = (state: EditorState) => {
    const {
        doc,
        storedMarks,
        selection: { empty, from, to, $from },
    } = state;
    const selected = empty ? [storedMarks ?? $from.marks()] : textNodes(doc.slice(from, to).content.content).map(Struct.get('marks'));
    const active = Struct.keys(inline).filter((key) => selected.length > 0 && selected.every((set) => inline[key].mark.isInSet(set)));
    return [...active, ...Struct.keys(blocks).filter((key) => blocks[key].active(state))];
};

// --- [TYPES] ---------------------------------------------------------------------------

const Format = Schema.Literals(Struct.keys(buttons));

const Event = UiSchema.TaggedEnum({ Updated: { value: Markdown.Document }, Committed: { value: Markdown.Document }, ChangedFormats: { formats: Schema.Array(Format) } });

const Args = Schema.Struct({ value: Markdown.Document, placeholder: Schema.optional(Schema.String), isEditable: Schema.Boolean, formatRequest: Schema.NullOr(Schema.Struct({ format: Format, id: Schema.Int })) });

interface InputRichText<Msg, R = never> extends InputField<Markdown.Document, Msg, R> {
    readonly placeholder?: string | undefined;
    readonly formats?: readonly (typeof Format.Type)[] | undefined;
}

// --- [PLUGINS] -------------------------------------------------------------------------

const keymapPlugin = keymap({
    ...Record.fromEntries(Record.values(buttons).flatMap(({ shortcut, run }) => (shortcut === undefined ? [] : [[shortcut, run] as const]))),
    'Mod-z': undo,
    'Mod-y': redo,
    'Mod-Shift-z': redo,
    'Mod-[': liftListItem(nodes.ListItem),
    'Mod-]': sinkListItem(nodes.ListItem),
    Enter: splitListItem(nodes.ListItem),
    'Shift-Enter': (state, dispatch) => {
        dispatch?.(state.tr.replaceSelectionWith(nodes.HardBreak.create()).scrollIntoView());
        return true;
    },
    Backspace: undoInputRule,
});

const markdownInputRules = inputRules({
    rules: [
        textblockTypeInputRule(/^(?<signs>#{1,6})\s$/v, nodes.Heading, ({ groups: { signs = '' } = {} }: RegExpMatchArray) => ({ level: signs.length })),
        textblockTypeInputRule(/^```$/v, nodes.CodeBlock),
        wrappingInputRule(/^\s*>\s$/v, nodes.Blockquote),
        wrappingInputRule(/^\s*[*+\-]\s$/v, nodes.List, { isOrdered: false }),
        wrappingInputRule(/^(?<startNumber>\d+)\.\s$/v, nodes.List, ({ groups: { startNumber } = {} }: RegExpMatchArray) => ({ isOrdered: true, startNumber: Number(startNumber) })),
    ],
});

// --- [EDITOR] --------------------------------------------------------------------------

const isSameDocument = Schema.toEquivalence(Markdown.Document);

const createReplacement = (state: EditorState, nextDoc: Node) => {
    const start = state.doc.content.findDiffStart(nextDoc.content);
    const end = state.doc.content.findDiffEnd(nextDoc.content);
    const overlap = start === null || end === null ? 0 : Math.max(0, start - Math.min(end.a, end.b));
    return start === null || end === null ? undefined : state.tr.replace(start, end.a + overlap, nextDoc.slice(start, end.b + overlap)).setMeta('addToHistory', false);
};

const Editor = Mount.makeStream('InputRichText.Editor', { args: Args }, (node: HTMLElement, initialArgs, changes) =>
    Stream.callback<typeof Event.Type>(
        Effect.fnUntraced(function* (queue) {
            const currentArgs = MutableRef.make(initialArgs);
            const reportedValues = MutableRef.make<readonly Markdown.Document[]>([initialArgs.value]);
            const committedValue = MutableRef.make(initialArgs.value);
            const offer = (event: typeof Event.Type) => {
                Queue.offerUnsafe(queue, event);
            };
            const commit = () => {
                const value = RichTextDocument.toMarkdown(view.state.doc);
                const previousValue = MutableRef.getAndSet(committedValue, value);
                (isSameDocument(previousValue, value) ? undefined : offer)?.(Event.Committed({ value }));
            };
            const report = (doc: Node) => {
                const value = RichTextDocument.toMarkdown(doc);
                MutableRef.update(reportedValues, Array.append(value));
                offer(Event.Updated({ value }));
                Queue.flushUnsafe(queue);
            };
            const apply = (transaction: Transaction) => {
                const state = view.state.apply(transaction);
                view.updateState(state);
                offer(Event.ChangedFormats({ formats: getActiveFormats(state) }));
                return state.doc;
            };
            const view: EditorView = yield* Effect.acquireRelease(
                Effect.sync(
                    () =>
                        new EditorView(
                            { mount: node },
                            {
                                state: EditorState.create({ doc: RichTextDocument.fromMarkdown(initialArgs.value), plugins: [history(), markdownInputRules, keymapPlugin, keymap(baseKeymap)] }),
                                editable: () => MutableRef.get(currentArgs).isEditable,
                                handleDOMEvents: { blur: commit },
                                handlePaste: ({ state, dispatch }, { clipboardData }) => {
                                    const { empty, from, to } = state.selection;
                                    const url = clipboardData?.getData('text/plain').trim() ?? '';
                                    const isLink = !empty && /^(?:https?:\/\/|mailto:)\S+$/v.test(url) && Markdown.isAllowedUrl(url);
                                    (isLink ? dispatch : undefined)?.(state.tr.addMark(from, to, marks.Link.create({ url })));
                                    return isLink;
                                },
                                decorations: ({ doc }) => {
                                    const { placeholder } = MutableRef.get(currentArgs);
                                    return RichTextDocument.isEmpty(doc) && placeholder !== undefined ? DecorationSet.create(doc, [Decoration.node(0, doc.content.size, { 'data-placeholder': placeholder })]) : null;
                                },
                                dispatchTransaction: (transaction) => {
                                    const doc = apply(transaction);
                                    (transaction.docChanged ? report : undefined)?.(doc);
                                },
                            },
                        ),
                ),
                (editorView) => Effect.sync(() => editorView.destroy()),
            );
            const replaceValue = (value: Markdown.Document) => {
                const transaction = createReplacement(view.state, RichTextDocument.fromMarkdown(value));
                MutableRef.set(reportedValues, [value]);
                MutableRef.set(committedValue, value);
                UndefinedOr.map(transaction, apply);
            };
            const applyArgs = (args: typeof Args.Type) => {
                const { formatRequest, isEditable, placeholder } = MutableRef.getAndSet(currentArgs, args);
                const values = MutableRef.get(reportedValues);
                const reportedIndex = values.findIndex((value) => value === args.value || isSameDocument(value, args.value));
                MutableRef.set(reportedValues, values.slice(Math.max(reportedIndex, 0)));
                (reportedIndex === -1 ? replaceValue : undefined)?.(args.value);
                (isEditable === args.isEditable && placeholder === args.placeholder ? undefined : view)?.setProps({});
                const requestedFormat = args.formatRequest === null || args.formatRequest.id === formatRequest?.id || view.composing ? undefined : args.formatRequest.format;
                (requestedFormat === undefined ? undefined : buttons[requestedFormat].run)?.(view.state, view.dispatch, view);
                (requestedFormat === undefined ? undefined : view)?.focus();
            };
            yield* changes.pipe(
                Stream.runForEach((args) => Effect.sync(() => applyArgs(args))),
                Effect.forkScoped,
            );
        }),
    ),
);

const RichText = Html.component({
    name: 'InputRichText',
    props: Schema.Struct({ value: Markdown.Document, placeholder: Schema.optional(Schema.String), formats: Schema.Array(Format), isEditable: Schema.Boolean }),
    model: Schema.Struct({ activeFormats: Schema.Array(Format), formatRequest: Args.fields.formatRequest }),
    message: Schema.Union([Event, Schema.TaggedStruct('PressedFormat', { format: Format })]),
    events: Event,
    restore: false,
}).make({
    init: () => ({ activeFormats: [], formatRequest: null }),
    update: { Updated: ($, event) => $.emit(event), Committed: ($, event) => $.emit(event), ChangedFormats: ($, { formats }) => $.evolve({ activeFormats: formats }), PressedFormat: ($, { format }) => $.evolve({ formatRequest: { format, id: ($.model.formatRequest?.id ?? 0) + 1 } }) },
    parts: (p, { activeFormats, formatRequest }) => {
        const { value, placeholder, formats, isEditable } = p.props;
        return p.child(Toolbar, {
            props: { items: formats.map((format) => ({ value: format })), disabled: !isEditable },
            parts: ({ root, button }) => ({
                activeFormats,
                toolbar: root,
                toolbarButton: button,
                formatButton: (format: typeof Format.Type) =>
                    p.part('button', (b) =>
                        b
                            .attr('type', 'button')
                            .on('mousedown', () => undefined, { preventDefault: 'always' })
                            .on('click', { _tag: 'PressedFormat' as const, format }),
                    ),
                editor: p.part('div', (b) => b.onMount(Editor({ value, isEditable, formatRequest, placeholder }))),
            }),
        });
    },
});

const InputRichText = Object.assign(
    <Msg, R = never>(h: Localized<Msg>, options: InputRichText<Msg, R>) => {
        const { key, value, onUpdate, onCommit, description, errors = [], disabled = false, busy = false, required = false, placeholder, formats = Format.literals.filter((format) => format !== 'underline') } = options;
        const labels = texts(h.reads.locale);
        const notes = [description, disabled, ...errors].filter(Predicate.isString);
        return RichText(h, {
            ...(key !== undefined && { key }),
            props: { value: value ?? { blocks: [] }, formats, isEditable: disabled === false && !busy, placeholder },
            onEmit: { Updated: (event) => onUpdate?.(event.value), Committed: (event) => onCommit?.(event.value), ChangedFormats: () => undefined },
            view: ({ activeFormats, toolbar, toolbarButton, formatButton, editor }) =>
                InputField<Msg, R>(h, { ...options, key: undefined, labelElement: 'legend', hasFrame: true, filled: (value?.blocks.length ?? 0) > 0 }, (field) =>
                    h.div
                        .key('body')
                        .class('part-InputRichText-body')
                        .children(
                            toolbar(h.div.key('toolbar'))
                                .attrs({ class: 'part-InputRichText-toolbar', 'aria-label': labels.formatting })
                                .children(
                                    formats.map((format) =>
                                        toolbarButton({ element: formatButton(format)(Part(h.button.key(format), 'button', { size: 'xs', variant: 'ghost', shape: 'square' })), value: format })
                                            .attrs({ 'aria-label': labels[format], title: labels[format], ...(format !== 'clear' && { 'aria-pressed': `${activeFormats.includes(format)}`, 'data-pressed': activeFormats.includes(format) ? '' : undefined }) })
                                            .children(Icon(h, buttons[format].icon)),
                                    ),
                                ),
                            editor(
                                field.group(
                                    h.div
                                        .key('editor')
                                        .attrs({
                                            class: 'part-InputRichText-editor',
                                            role: 'textbox',
                                            'aria-multiline': 'true',
                                            'aria-placeholder': placeholder,
                                            'aria-description': notes.length === 0 ? undefined : notes.join('. '),
                                            'aria-required': required ? 'true' : undefined,
                                            'aria-disabled': disabled === false ? undefined : 'true',
                                            'aria-invalid': errors.length > 0 ? 'true' : undefined,
                                        }),
                                ),
                            ),
                        ),
                ),
        });
    },
    { Format },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputRichText };
