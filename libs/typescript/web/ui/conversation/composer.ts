import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { SearchMatcher } from '@rasm/search/matcher';
import { ExternalDrop } from '@rasm/web-interaction/drag/external';
import { TextEditor } from '@rasm/web-interaction/text/editor';
import { TokenText } from '@rasm/web-interaction/text/token-text';
import { TextTrigger } from '@rasm/web-interaction/text/trigger';
import { Array, Duration, Effect, Equal, Option, Record, Schema, String } from 'effect';
import { Prompt } from 'effect/ai';
import { Command, Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand, HtmlFiles, HtmlSubscription } from 'effect/ui/html';
import { ArrowUp, Mic, Paperclip, Square, X } from 'lucide';
import { ActionButton } from '#/actions/button';
import { Icon } from '#/display/icon';
import { ListItem } from '#/display/list-item';
import type { Localized } from '#/localized';
import { Part } from '#/part';

// --- [TYPES] ---------------------------------------------------------------------------

const Draft = Schema.Array(Prompt.UserMessagePart);

const Mention = Schema.Struct({ mention: Schema.Struct({ trigger: Schema.String, id: Schema.String }) });

const MentionOption = Schema.Struct({ id: Schema.String, label: Schema.String });

const Mentions = Schema.Record(Schema.String, Schema.Array(MentionOption));

const FileList = Schema.Array(Schema.instanceOf(File));

const Message = UiSchema.TaggedEnum({
    EditorReported: { event: TextEditor.Event },
    PointerChanged: { isTouch: Schema.Boolean },
    OptionSelected: { id: Schema.String },
    FilesAdded: { files: FileList },
    FilesRead: { parts: Draft, unreadableCount: Schema.Int, refusedCount: Schema.Int },
    SubmitPressed: { isKeyPress: Schema.Boolean },
    StopPressed: { isKeyPress: Schema.Boolean },
    FileRemoved: { index: Schema.Int },
    CompletionAccepted: { isWhole: Schema.Boolean },
    CompletionDismissed: {},
    RecordPressed: { x: Schema.Finite },
    HoldElapsed: { pressId: Schema.Int },
    PointerMoved: { x: Schema.Finite },
    PointerReleased: { cancelled: Schema.Boolean },
    RecordToggled: {},
});

const Events = UiSchema.TaggedEnum({ DraftChanged: { draft: Draft }, Submitted: { draft: Draft }, CompletionAccepted: { text: Schema.String, isWhole: Schema.Boolean }, CompletionDismissed: {}, StopPressed: {}, RecordingStarted: {}, RecordingEnded: { cancelled: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAFT]

const isMention = Schema.is(Mention);

const isFile = (part: Prompt.UserMessagePart): part is Prompt.FilePart => part.type === 'file';

const createToken = ({ trigger, id }: (typeof Mention.Type)['mention'], label: string): typeof TokenText.Token.Type => ({ type: 'mention', value: id, label, source: label, data: { trigger } });

const toTokenText = (draft: typeof Draft.Type): TokenText => TokenText.of(...draft.flatMap((part) => (part.type === 'text' ? [isMention(part.options) ? createToken(part.options.mention, part.text) : part.text] : [])));

const replaceText = (draft: typeof Draft.Type, { parts }: TokenText): typeof Draft.Type => [
    ...parts.filter((part) => part !== '').map((part) => (typeof part === 'string' ? Prompt.textPart({ text: part }) : Prompt.textPart({ text: part.label, options: { mention: { trigger: part.data?.['trigger'] ?? '', id: part.value } } }))),
    ...draft.filter(isFile),
];

const getFileName = ({ fileName, mediaType }: Prompt.FilePart): string => fileName ?? mediaType;

const canSubmit = (draft: typeof Draft.Type): boolean => draft.some(isFile) || String.hasNonWhitespace(toTokenText(draft).label);

// --- [MENTIONS]

const rankOptions = SearchMatcher.default.rank({ fields: { label: { value: ({ label }: typeof MentionOption.Type) => label, bound: 'start' } } });

const createRules = (mentions: typeof Mentions.Type): readonly (typeof TextTrigger.Rule.Type)[] => Record.collect(mentions, (sign, options) => ({ sign, maxWords: options.reduce((most, { label }) => Math.max(most, label.split(/\s+/v).length), 1) }));

const filterOptions = (match: Option.Option<typeof TextTrigger.Match.Type>, mentions: typeof Mentions.Type) => Option.match(match, { onNone: () => [], onSome: ({ sign, query }) => (query === '' ? (mentions[sign] ?? []) : rankOptions(mentions[sign] ?? [], query).map(({ item }) => item)) });

const getActiveIndex = (options: readonly (typeof MentionOption.Type)[], activeId: string | null): number =>
    Math.max(
        0,
        options.findIndex(({ id }) => id === activeId),
    );

const getQuery = ({ sign, query }: typeof TextTrigger.Match.Type): string => `${sign}${query}`;

const insertMention = (text: TokenText, match: typeof TextTrigger.Match.Type, { id, label }: typeof MentionOption.Type, keepsQuery: boolean): TokenText => {
    const { sign, end } = match;
    const separator = /^\s/v.test(text.text.slice(end)) ? '' : ' ';
    return text.replace(match, TokenText.of(createToken({ trigger: sign, id }, `${sign}${label}`), keepsQuery ? ` ${getQuery(match)}` : separator));
};

// --- [EFFECTS]

const ReadFiles = Command.make('composer/ReadFiles', { args: { files: FileList } }, ({ files }) =>
    Effect.map(
        Effect.partition(files, (file) => Effect.map(HtmlFiles.readAsBytes(file), (data) => Prompt.filePart({ data, fileName: file.name, mediaType: file.type === '' ? 'application/octet-stream' : file.type })), { concurrency: 'unbounded' }),
        ([parts, errors]) => ({ parts, unreadableCount: errors.length }),
    ),
);

const HoldDelay = Command.make('composer/HoldDelay', { args: { delay: Schema.Duration } }, ({ delay }) => Effect.sleep(delay));

const readFiles = (files: typeof FileList.Type, accept: readonly string[]) => {
    const acceptedFiles = files.filter((file) => ExternalDrop.matches(accept, file));
    return Command.map(ReadFiles.make({ files: acceptedFiles }), ({ parts, unreadableCount }) => Message.FilesRead({ parts, unreadableCount, refusedCount: files.length - acceptedFiles.length }));
};

// --- [EVENTS]

const selectMention = ({ draft, mentions }: { readonly draft: typeof Draft.Type; readonly mentions: typeof Mentions.Type }, match: Option.Option<typeof TextTrigger.Match.Type>, id: string | undefined, keepsQuery = false) =>
    Option.toArray(
        Option.gen(function* () {
            const query = yield* match;
            const option = yield* Array.findFirst(mentions[query.sign] ?? [], (candidate) => candidate.id === id);
            return Events.DraftChanged({ draft: replaceText(draft, insertMention(toTokenText(draft), query, option, keepsQuery)) });
        }),
    );

// --- [TEXTS]

const translations = translate(
    'en',
    {
        send: 'Send',
        sendNext: 'Send next',
        stop: 'Stop',
        attachFiles: 'Attach files',
        removeFile: (name: string) => `Remove ${name}`,
        startRecording: 'Speak',
        stopRecording: 'Finish speaking',
        slideToCancel: 'Slide away to cancel',
        queue: 'Sent next',
        suggestions: 'Suggestions',
        suggestionCount: (count: number, format: Format) => format.count(count, { one: 'suggestion', other: 'suggestions' }),
        unreadableFiles: (count: number, format: Format) => `${format.count(count, { one: 'file', other: 'files' })} could not be read`,
        refusedFiles: (count: number, format: Format) => `${format.count(count, { one: 'file', other: 'files' })} of a kind that is not accepted`,
    },
    {
        ar: {
            send: 'إرسال',
            sendNext: 'إرسال لاحقًا',
            stop: 'إيقاف',
            attachFiles: 'إرفاق ملفات',
            removeFile: (name) => `إزالة ${name}`,
            startRecording: 'تحدّث',
            stopRecording: 'إنهاء التحدث',
            slideToCancel: 'اسحب بعيدًا للإلغاء',
            queue: 'يُرسل لاحقًا',
            suggestions: 'اقتراحات',
            suggestionCount: (count, format) => format.plural(count, { zero: 'لا اقتراحات', one: 'اقتراح واحد', two: 'اقتراحان', few: `${format.number(count)} اقتراحات`, many: `${format.number(count)} اقتراحًا`, other: `${format.number(count)} اقتراح` }),
            unreadableFiles: (count, format) => format.plural(count, { zero: '', one: 'تعذّرت قراءة ملف', two: 'تعذّرت قراءة ملفين', few: `تعذّرت قراءة ${format.number(count)} ملفات`, many: `تعذّرت قراءة ${format.number(count)} ملفًا`, other: `تعذّرت قراءة ${format.number(count)} ملف` }),
            refusedFiles: (count, format) => format.plural(count, { zero: '', one: 'نوع ملف غير مقبول', two: 'نوع ملفين غير مقبول', few: `نوع ${format.number(count)} ملفات غير مقبول`, many: `نوع ${format.number(count)} ملفًا غير مقبول`, other: `نوع ${format.number(count)} ملف غير مقبول` }),
        },
        fa: {
            send: 'ارسال',
            sendNext: 'ارسال در نوبت',
            stop: 'توقف',
            attachFiles: 'پیوست فایل',
            removeFile: (name) => `برداشتن ${name}`,
            startRecording: 'صحبت کنید',
            stopRecording: 'پایان صحبت',
            slideToCancel: 'برای لغو به کنار بکشید',
            queue: 'در نوبت ارسال',
            suggestions: 'پیشنهادها',
            suggestionCount: (count, format) => format.count(count, { other: 'پیشنهاد' }),
            unreadableFiles: (count, format) => `${format.count(count, { other: 'فایل' })} خوانده نشد`,
            refusedFiles: (count, format) => `نوع ${format.count(count, { other: 'فایل' })} پذیرفته نیست`,
        },
    },
);

// --- [FIELD]

const startsRightToLeft = /^\P{L}*[\p{Script=Arabic}\p{Script=Hebrew}\p{Script=Nko}\p{Script=Syriac}\p{Script=Thaana}]/v;

const FieldRef = Html.ref('ComposerField', 'div');

const OptionRef = Html.ref('ComposerOption', 'li');

const focusField = (isKeyPress: boolean) => (isKeyPress ? [HtmlCommand.focus(FieldRef, () => Component.noop)] : []);

const Input = Part(
    Html.component({
        name: 'Composer',
        props: Schema.Struct({ draft: Draft, mentions: Mentions, completion: Schema.String, canAttach: Schema.Boolean, accept: Schema.Array(Schema.String), isListening: Schema.Boolean, holdDelay: Schema.Duration, cancelDistance: Schema.Finite }),
        model: Schema.Struct({ selection: TokenText.Span, match: Schema.Option(TextTrigger.Match), activeId: Schema.NullOr(Schema.String), isTouch: Schema.Boolean, unreadableCount: Schema.Int, refusedCount: Schema.Int, pressId: Schema.Int, pressX: Schema.NullOr(Schema.Finite), isHold: Schema.Boolean }),
        message: Message,
        events: Events,
    }).make({
        init: ({ props: { draft } }) => {
            const { length } = toTokenText(draft);
            return { selection: { start: length, end: length }, match: Option.none(), activeId: null, isTouch: false, unreadableCount: 0, refusedCount: 0, pressId: 0, pressX: null, isHold: false };
        },
        subscriptions: ({ model: { pressX } }) => [
            HtmlSubscription.onMediaQuery('(pointer: coarse)', (isTouch) => Message.PointerChanged({ isTouch })),
            pressX !== null && HtmlSubscription.onDocument('pointerup', Message.PointerReleased({ cancelled: false })),
            pressX !== null && HtmlSubscription.onDocument('pointercancel', Message.PointerReleased({ cancelled: true })),
        ],
        update: {
            EditorReported: ($, { event }) => {
                const { draft, mentions } = $.props;
                const { match, activeId } = $.model;
                return TextEditor.Event.match(event, {
                    Edited: ({ value, selection }) => $.evolve({ selection, unreadableCount: 0, refusedCount: 0 }).emit(Events.DraftChanged({ draft: replaceText(draft, value) })),
                    Selected: ({ selection }) => $.evolve({ selection }),
                    Matched: ({ match: nextMatch }) => $.evolve({ match: nextMatch, activeId: Equal.equals(Option.map(nextMatch, getQuery), Option.map(match, getQuery)) ? activeId : null }),
                    Stepped: ({ by }) => {
                        const options = filterOptions(match, mentions);
                        const nextId = options[(getActiveIndex(options, activeId) + by + options.length) % options.length]?.id ?? null;
                        return $.evolve({ activeId: nextId }).run(...Array.fromNullishOr(nextId).map((id) => HtmlCommand.scrollIntoView(OptionRef.at(id), () => Component.noop, { block: 'nearest' })));
                    },
                    Chosen: ({ match: chosenMatch, keepQuery }) => {
                        const chosenOptions = filterOptions(Option.some(chosenMatch), mentions);
                        return $.emit(...selectMention($.props, Option.some(chosenMatch), chosenOptions[getActiveIndex(chosenOptions, activeId)]?.id, keepQuery));
                    },
                    Submitted: () => (canSubmit(draft) ? $.emit(Events.Submitted({ draft })) : $.model),
                    Received: ({ files }) => $.run(readFiles(files, $.props.accept)),
                });
            },
            PointerChanged: ($, { isTouch }) => $.evolve({ isTouch }),
            OptionSelected: ($, { id }) => $.emit(...selectMention($.props, $.model.match, id)),
            SubmitPressed: ($, { isKeyPress }) => (canSubmit($.props.draft) ? $.emit(Events.Submitted({ draft: $.props.draft })).run(...focusField(isKeyPress)) : $.model),
            StopPressed: ($, { isKeyPress }) => $.emit(Events.StopPressed()).run(...focusField(isKeyPress)),
            FilesAdded: ($, { files }) => $.run(readFiles(files, $.props.accept)),
            FilesRead: ($, { parts, unreadableCount, refusedCount }) => $.evolve({ unreadableCount, refusedCount }).emit(...(parts.length === 0 ? [] : [Events.DraftChanged({ draft: [...$.props.draft, ...parts] })])),
            FileRemoved: ($, { index }) => $.emit(Events.DraftChanged({ draft: Array.remove($.props.draft, index) })).run(HtmlCommand.focus(FieldRef, () => Component.noop)),
            CompletionAccepted: ($, { isWhole }) => {
                const { completion, draft } = $.props;
                const text = isWhole ? completion : (/^\s*\S+/v.exec(completion)?.[0] ?? completion);
                return $.emit(Events.DraftChanged({ draft: replaceText(draft, TokenText.of(...toTokenText(draft).parts, text)) }), Events.CompletionAccepted({ text, isWhole: text === completion }));
            },
            CompletionDismissed: ($) => $.emit(Events.CompletionDismissed()),
            RecordPressed: ($, { x }) => {
                const pressId = $.model.pressId + 1;
                return $.props.isListening
                    ? $.evolve({ pressId, pressX: null, isHold: false }).emit(Events.RecordingEnded({ cancelled: false }))
                    : $.evolve({ pressId, pressX: x, isHold: false })
                          .emit(Events.RecordingStarted())
                          .run(Command.map(HoldDelay.make({ delay: $.props.holdDelay }), () => Message.HoldElapsed({ pressId })));
            },
            HoldElapsed: ($, { pressId }) => (pressId === $.model.pressId && $.model.pressX !== null ? $.evolve({ isHold: true }) : $.model),
            PointerMoved: ($, { x }) => ($.model.pressX !== null && Math.abs(x - $.model.pressX) > $.props.cancelDistance ? $.evolve({ pressX: null, isHold: false }).emit(Events.RecordingEnded({ cancelled: true })) : $.model),
            PointerReleased: ($, { cancelled }) => $.evolve({ pressX: null, isHold: false }).emit(...($.model.isHold || cancelled ? [Events.RecordingEnded({ cancelled })] : [])),
            RecordToggled: ($) => $.emit($.props.isListening ? Events.RecordingEnded({ cancelled: false }) : Events.RecordingStarted()),
        },
        parts: (p, { selection, match, activeId, isTouch, unreadableCount, refusedCount, pressX }) => {
            const { draft, mentions, completion, canAttach } = p.props;
            const value = toTokenText(draft);
            const accepts = canAttach ? ['Files'] : [];
            const options = filterOptions(match, mentions);
            const activeOption = options[getActiveIndex(options, activeId)];
            const isListOpen = activeOption !== undefined;
            const listId = p.id('list');
            const getOptionId = (id: string) => `${listId}-${id}`;
            const canComplete = completion !== '' && !isListOpen && selection.start === value.length;
            const completionKeys: Record.ReadonlyRecord<string, typeof Message.Type> = canComplete ? { Tab: Message.CompletionAccepted({ isWhole: true }), [startsRightToLeft.test(value.text) ? 'ArrowLeft' : 'ArrowRight']: Message.CompletionAccepted({ isWhole: false }), Escape: Message.CompletionDismissed() } : {};
            return {
                isListOpen,
                unreadableCount,
                refusedCount,
                isPressed: pressX !== null,
                completion: canComplete ? completion : '',
                sign: Option.match(match, { onNone: () => '', onSome: ({ sign }) => sign }),
                optionIds: new Set(options.map(({ id }) => id)),
                field: p.part('div', (b) =>
                    b
                        .ref(FieldRef)
                        .attrs({
                            role: 'textbox',
                            tabindex: '0',
                            dir: value.length === 0 ? undefined : 'auto',
                            enterkeyhint: isTouch ? 'enter' : 'send',
                            'aria-multiline': 'true',
                            'aria-autocomplete': completion === '' ? 'list' : 'both',
                            'aria-controls': isListOpen ? listId : undefined,
                            'aria-activedescendant': isListOpen ? getOptionId(activeOption.id) : undefined,
                        })
                        .on('keydown', ({ key, composing, shift, ctrl, alt, meta }) => (composing || shift || ctrl || alt || meta ? undefined : completionKeys[key]), { preventDefault: true })
                        .onMount(TextEditor({ value, triggers: createRules(mentions), hasSuggestions: isListOpen, accept: accepts, submitKey: isTouch ? undefined : 'Enter' }).pipe(Mount.map((event) => Message.EditorReported({ event })))),
                ),
                toolbar: p.part('div', (b) => b.on('mousedown', () => undefined, { preventDefault: 'always' })),
                list: p.part('ul', (b) => b.attrs({ id: listId, role: 'listbox' })),
                option: p.part('li', (b, id: string) =>
                    b
                        .ref(OptionRef.at(id))
                        .attrs({ id: getOptionId(id), role: 'option', 'aria-selected': id === activeOption?.id ? 'true' : 'false' })
                        .on('mousedown', () => undefined, { preventDefault: 'always' })
                        .on('click', Message.OptionSelected({ id })),
                ),
                dropTarget: p.part('div', (b) => b.dropTarget({ accepts }).on('drop', ({ files }) => Message.FilesAdded({ files }))),
                fileInput: p.part('input', (b) =>
                    b
                        .attrs({ type: 'file', multiple: '' })
                        .value('')
                        .on('change', ({ files }) => Message.FilesAdded({ files })),
                ),
                removeButton: p.part('button', (b, index: number) => b.attr('type', 'button').on('click', Message.FileRemoved({ index }))),
                submitButton: p.part('button', (b) => b.on('click', ({ clickCount }) => Message.SubmitPressed({ isKeyPress: clickCount === 0 }))),
                stopButton: p.part('button', (b) => b.on('click', ({ clickCount }) => Message.StopPressed({ isKeyPress: clickCount === 0 }))),
                recordButton: p.part('button', (b) =>
                    b
                        .attr('type', 'button')
                        .on('pointerdown', ({ button, x }) => (button === 0 ? Message.RecordPressed({ x }) : undefined), { capturePointer: true })
                        .on('pointermove', ({ x }) => (pressX === null ? undefined : Message.PointerMoved({ x })))
                        .on('click', ({ clickCount }) => (clickCount === 0 ? Message.RecordToggled() : undefined)),
                ),
            };
        },
    }),
);

// --- [VIEW]

const Composer = <Msg, R = never>(
    h: Localized<Msg>,
    options: {
        readonly key?: string;
        readonly label: string;
        readonly value: typeof Draft.Type;
        readonly onUpdate: (value: typeof Draft.Type) => Msg;
        readonly onSend: (draft: typeof Draft.Type) => Msg;
        readonly busy?: boolean;
        readonly onStop?: Msg;
        readonly queuedDrafts?: readonly (typeof Draft.Type)[];
        readonly placeholder?: string;
        readonly mentions?: Record.ReadonlyRecord<string, readonly ({ readonly id: string } & ListItem<Msg, R>)[]>;
        readonly attachments?: { readonly accept?: readonly string[] };
        readonly completion?: { readonly text: string; readonly onAccept: (completion: { readonly text: string; readonly isWhole: boolean }) => Msg; readonly onDismiss: Msg };
        readonly interimTranscript?: string;
        readonly voice?: { readonly holdDelay?: Duration.Input; readonly cancelDistance?: number; readonly isListening: boolean; readonly level: number; readonly onStart: Msg; readonly onEnd: (end: { readonly cancelled: boolean }) => Msg };
        readonly leading?: View.Input<Msg, R>;
        readonly trailing?: View.Input<Msg, R>;
    },
): View.Child<Msg, R> => {
    const { key, label, value, onUpdate, onSend, busy = false, onStop, queuedDrafts = [], placeholder, mentions = {}, attachments, completion, interimTranscript = '', voice, leading, trailing } = options;
    const text = translations(h.reads.locale);
    const files = value.flatMap((part, index) => (isFile(part) ? [{ name: getFileName(part), index }] : []));
    const isSubmittable = canSubmit(value);
    const isListening = voice?.isListening ?? false;
    const iconButton = { shape: 'square', size: 's' } as const;
    const drawGhostButton = (name: string, icon: typeof Square) => Part(h.button.attr('aria-label', name), 'button', { ...iconButton, variant: 'ghost' }).children(Icon(h, icon));
    return Input(h, {
        ...(key !== undefined && { key }),
        props: { draft: value, mentions, completion: completion?.text ?? '', canAttach: attachments !== undefined, accept: attachments?.accept ?? [], isListening, holdDelay: Duration.fromInputUnsafe(voice?.holdDelay ?? '300 millis'), cancelDistance: voice?.cancelDistance ?? 64 },
        onEmit: {
            DraftChanged: ({ draft }) => onUpdate(draft),
            Submitted: ({ draft }) => onSend(draft),
            CompletionAccepted: ({ text: acceptedText, isWhole }) => completion?.onAccept({ text: acceptedText, isWhole }),
            CompletionDismissed: () => completion?.onDismiss,
            StopPressed: () => onStop,
            RecordingStarted: () => voice?.onStart,
            RecordingEnded: ({ cancelled }) => voice?.onEnd({ cancelled }),
        },
        view: (input) => {
            const suggestedText = `${input.completion}${interimTranscript}`;
            const canStop = busy && onStop !== undefined;
            const fileErrors = [input.unreadableCount > 0 ? text.unreadableFiles(input.unreadableCount) : '', input.refusedCount > 0 ? text.refusedFiles(input.refusedCount) : ''].filter(String.isNonEmpty).join('. ');

            return input
                .dropTarget(h.div.attrs({ class: 'part-Composer', role: 'group', 'aria-label': label }))
                .children(
                    queuedDrafts.length === 0 ? undefined : h.ol.attrs({ class: 'part-Composer-queue', 'aria-label': text.queue }).children(queuedDrafts.map((draft, index) => h.li.key(`${index}`).children([toTokenText(draft).label, ...draft.filter(isFile).map(getFileName)].filter(String.isNonEmpty).join(', ')))),
                    input.isListOpen ? input.list(Part(h.ul.attr('aria-label', text.suggestions), 'popup')).children((mentions[input.sign] ?? []).filter(({ id }) => input.optionIds.has(id)).map((option) => ListItem(h, option, input.option(Part(h.li.key(option.id), 'item'), option.id)))) : undefined,
                    Part(h.div, 'inputGroup').children(
                        files.length === 0 ? undefined : h.ul.class('part-Composer-files').children(files.map(({ name, index }) => Part(h.li.key(`${index} ${name}`), 'badge').children(name, input.removeButton(drawGhostButton(text.removeFile(name), X), index)))),
                        input.field(h.div.attrs({ 'aria-label': label, 'aria-placeholder': suggestedText === '' ? placeholder : undefined, 'aria-description': input.completion === '' ? undefined : input.completion, 'data-suggestion': suggestedText === '' ? undefined : suggestedText })),
                        input
                            .toolbar(h.div)
                            .children(
                                leading,
                                attachments === undefined ? undefined : Part(h.label.class('part-Composer-attachButton'), 'button', { ...iconButton, variant: 'ghost' }).children(input.fileInput(h.input.attrs({ accept: attachments.accept?.join(','), 'aria-label': text.attachFiles })), Icon(h, Paperclip)),
                                h.span.class('part-Composer-spacer'),
                                trailing,
                                isListening ? h.span.attrs({ class: 'part-Composer-level', 'aria-hidden': 'true' }).style({ '--composer-level': `${voice?.level ?? 0}` }) : undefined,
                                input.isPressed ? h.span.children(text.slideToCancel) : undefined,
                                voice === undefined ? undefined : input.recordButton(isListening ? drawGhostButton(text.stopRecording, Square) : drawGhostButton(text.startRecording, Mic)),
                                canStop ? ActionButton(h, { ...iconButton, label: text.stop, leading: Icon(h, Square), variant: isSubmittable ? 'ghost' : 'solid', part: (button) => input.stopButton(button) }).key('stop') : undefined,
                                canStop && !isSubmittable ? undefined : ActionButton(h, { ...iconButton, label: busy ? text.sendNext : text.send, leading: Icon(h, ArrowUp), variant: 'solid', disabled: !isSubmittable, part: (button) => input.submitButton(button) }).key('submit'),
                            ),
                    ),
                    fileErrors === '' ? undefined : Part(h.p.key('errors').attr('role', 'alert'), 'error').children(fileErrors),
                    h.output.attr('data-visually-hidden', '').children(input.isListOpen ? text.suggestionCount(input.optionIds.size) : ''),
                );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Composer };
