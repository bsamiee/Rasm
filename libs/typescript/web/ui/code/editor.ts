import type { LanguageSupport } from '@codemirror/language';
import type { Command } from '@codemirror/view';
import { Locale } from '@rasm/intl/locale';
import { Context, Effect, Layer, type Record, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import type { CodeDocument } from '#/code/document';
import { EditorProps } from '#/code/editor-props';
import type { CodePane } from '#/code/pane';
import { UiError } from '#/errors';
import { LocaleProvider } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = Pick<Parameters<typeof CodePane>[3], 'extensions' | 'history'> & { readonly languages?: Record.ReadonlyRecord<string, () => Promise<LanguageSupport>> | undefined };

const EditorSetup = Context.Reference<Options & { readonly documents: Map<string, CodeDocument> }>('@rasm/web-ui/code/editor/EditorSetup', { defaultValue: () => ({ documents: new Map() }) });

const Message = UiSchema.TaggedEnum({ Reported: { event: EditorProps.Event } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const withLineBreaks = (value: string, input: string): string => (value.includes('\r\n') ? input.replaceAll('\n', '\r\n') : input);

const Pane = Mount.makeStream('CodeEditorPane', { args: Schema.Struct({ ...EditorProps.fields, revision: Schema.Natural, locale: Schema.optionalKey(Locale) }) }, (node: HTMLElement, initial, changes) => {
    const value = withLineBreaks(initial.value, node.querySelector('textarea')?.value ?? initial.value.replaceAll('\r\n', '\n'));
    const input = value === initial.value ? Stream.empty : Stream.succeed(EditorProps.Event.Updated({ value }));
    const paneModule = Effect.tryPromise({ try: () => import('#/code/pane'), catch: UiError.from({ _tag: 'Missing' }, 'editor') });
    const mounted = Effect.zipWith(paneModule, EditorSetup, ({ CodePane: mountPane }, setup) => mountPane(node, { ...initial, value }, changes, setup));
    return Stream.concat(input, Stream.unwrap(mounted)).pipe(
        Stream.map((event) => Message.Reported({ event })),
        Stream.tapError(Effect.logWarning),
        Stream.catchCause(() => Stream.empty),
    );
});

const Editor = Html.component({ name: 'CodeEditor', props: EditorProps, model: Schema.Struct({ isMounted: Schema.Boolean, revision: Schema.Natural }), message: Message, events: EditorProps.Event, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => ({ isMounted: false, revision: 0 }),
    update: { Reported: ($, { event }) => $.evolve({ isMounted: (isMounted) => isMounted || event._tag === 'Mounted', revision: (revision) => revision + (event._tag === 'Updated' ? 1 : 0) }).emit(event) },
    view: (h, { isMounted, revision }) => {
        const { value, label, name, description, rows, content = 'code', placeholder, disabled = false, invalid = false } = h.props;
        const { locale } = h.reads;
        const codeAttributes = content === 'code' ? { dir: 'ltr', spellcheck: 'false', translate: 'no' } : { dir: 'auto' };
        const field = h.textarea
            .key('field')
            .attrs({ class: 'part-CodeEditor-field', name, placeholder, rows: `${rows?.minimum ?? 3}`, ...codeAttributes, disabled: disabled ? '' : undefined, 'aria-label': label, 'aria-description': description, 'aria-invalid': invalid ? 'true' : undefined })
            .value(value)
            .on('input', ({ value: input }) => Message.Reported({ event: EditorProps.Event.Updated({ value: withLineBreaks(value, input) }) }));
        const hiddenInput = name === undefined ? undefined : h.input.key('hiddenInput').attrs({ type: 'hidden', name, value });
        return h.div
            .attrs({ class: 'part-CodeEditor', 'data-content': content, 'data-invalid': invalid ? '' : undefined, 'data-disabled': disabled ? '' : undefined })
            .style({ ...(rows !== undefined && { '--rows': `${rows.minimum}` }), ...(rows?.maximum !== undefined && { '--rows-maximum': `${rows.maximum}` }) })
            .onMount(Pane({ ...h.props, revision, ...(locale !== undefined && { locale }) }))
            .children([isMounted ? hiddenInput : field, h.div.key('host').attrs({ class: 'part-CodeEditor-host' })]);
    },
});

const CodeEditor = Object.assign(
    <Msg>(
        h: Html.H<Msg>,
        {
            key,
            onUpdate,
            onSelectionChange,
            onBreakpointsChange,
            onLinkOpen,
            onSubmit,
            onFocusChange,
            ...props
        }: typeof EditorProps.Type & {
            readonly key?: string;
            readonly onUpdate: (value: string) => Msg;
            readonly onSelectionChange?: (selection: typeof EditorProps.Selection.Type) => Msg;
            readonly onBreakpointsChange?: (lines: readonly number[]) => Msg;
            readonly onLinkOpen?: (url: string) => Msg;
            readonly onSubmit?: Msg;
            readonly onFocusChange?: (focused: boolean) => Msg;
        },
    ) =>
        Editor(h, {
            ...(key !== undefined && { key }),
            props,
            onEmit: {
                Mounted: () => undefined,
                Updated: ({ value }) => onUpdate(value),
                SelectionChanged: ({ selection }) => onSelectionChange?.(selection),
                BreakpointsChanged: ({ breakpoints }) => onBreakpointsChange?.(breakpoints),
                LinkOpened: ({ url }) => onLinkOpen?.(url),
                Submitted: () => onSubmit,
                FocusChanged: ({ focused }) => onFocusChange?.(focused),
            },
        }),
    {
        layer: (options: Options): Layer.Layer<never> => Layer.sync(EditorSetup, () => ({ ...options, documents: new Map() })),
        run: (document: string, command: Command, pane?: string): Effect.Effect<boolean> => Effect.map(EditorSetup, ({ documents }) => documents.get(document)?.run(command, pane) ?? false),
        close: (document: string): Effect.Effect<boolean> => Effect.map(EditorSetup, ({ documents }) => documents.delete(document)),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodeEditor };
