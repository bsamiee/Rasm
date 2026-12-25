import { Digits } from '@rasm/intl/digits';
import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { ActionToolbar } from '@rasm/web-ui/actions/toolbar';
import { decorate } from '@rasm/web-ui/decorate';
import { Icon } from '@rasm/web-ui/display/icon';
import { Notice } from '@rasm/web-ui/feedback/notice';
import { FindBar } from '@rasm/web-ui/input/find-bar';
import { FindQuery } from '@rasm/web-ui/input/find-query';
import { InputText } from '@rasm/web-ui/input/text';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { Array, Effect, Match, Number, Option, Predicate, Record, Redacted, Schema, Stream, String, Struct } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlFiles, HtmlKeyboard } from 'effect/ui/html';
import { Input } from 'effect/ui/kit';
import { Download, Hand, Highlighter, type IconNode, Minus, PenLine, Plus, RotateCw, Search, Type } from 'lucide';
import { AnnotationEditorType, AnnotationMode, getPdfFilenameFromUrl } from 'pdfjs-dist/legacy/build/pdf.mjs';
import { ScrollMode, SpreadMode } from 'pdfjs-dist/legacy/web/pdf_viewer.mjs';
import { WebMediaError } from '#/errors';
import { Pdfjs } from '#/view/pdf/pdfjs';

// --- [VALUES] --------------------------------------------------------------------------

const fitScales = ['page-fit', 'page-width'] as const satisfies readonly (typeof Pdfjs.ScaleValue.Type)[];

const editorIcons = { Highlight: Highlighter, Text: Type, Drawing: PenLine } as const satisfies Partial<Record<typeof Pdfjs.Editor.Type, IconNode>>;

const pageSteps = { ArrowUp: 1, ArrowDown: -1, PageUp: 10, PageDown: -10 } as const;

const previewOptions = { disableStream: true, disableAutoFetch: true, removePageBorders: true, annotationEditorMode: AnnotationEditorType.DISABLE, annotationMode: AnnotationMode.ENABLE, text: 'Off', scrollMode: ScrollMode.PAGE, spreadMode: SpreadMode.NONE } as const;

const PageRef = Html.ref('PdfReaderPage', 'input');

const readNumber = Schema.decodeOption(Digits.Numeral);

const formatPageLabel = (pageLabel: string, format: Format) => Option.match(readNumber(pageLabel), { onNone: () => pageLabel, onSome: (page) => format.number(page, { useGrouping: false }) });

const toolTexts = translate(
    'en',
    { tools: 'Document tools', zoomOut: 'Zoom out', zoomIn: 'Zoom in', fit: 'Fit', 'page-fit': 'Fit page', 'page-width': 'Fit width', rotate: 'Rotate', pan: 'Pan', annotate: 'Annotate', Highlight: 'Highlight', Text: 'Text', Drawing: 'Draw' },
    {
        fa: { tools: 'ابزارهای سند', zoomOut: 'کوچک‌نمایی', zoomIn: 'بزرگ‌نمایی بیشتر', fit: 'اندازه', 'page-fit': 'اندازهٔ صفحه', 'page-width': 'اندازهٔ عرض', rotate: 'چرخش', pan: 'جابه‌جایی', annotate: 'حاشیه‌نویسی', Highlight: 'برجسته‌سازی', Text: 'متن', Drawing: 'طراحی' },
        ar: { tools: 'أدوات المستند', zoomOut: 'تصغير', zoomIn: 'تكبير', fit: 'ملاءمة', 'page-fit': 'ملاءمة الصفحة', 'page-width': 'ملاءمة العرض', rotate: 'تدوير', pan: 'تحريك', annotate: 'إضافة تعليقات', Highlight: 'تمييز', Text: 'نص', Drawing: 'رسم' },
    },
);

const documentTexts = translate(
    'en',
    { document: 'Document', find: 'Find', download: 'Download', saveFailed: 'Download failed', page: 'Page', pages: (count: number, format: Format) => `of ${format.number(count)}`, missingPage: 'No such page' },
    {
        fa: { document: 'سند', find: 'جست‌وجو', download: 'بارگیری', saveFailed: 'بارگیری انجام نشد', page: 'صفحه', pages: (count, format) => `از ${format.number(count)}`, missingPage: 'چنین صفحه‌ای نیست' },
        ar: { document: 'المستند', find: 'بحث', download: 'تنزيل', saveFailed: 'تعذّر التنزيل', page: 'الصفحة', pages: (count, format) => `من ${format.number(count)}`, missingPage: 'لا توجد صفحة كهذه' },
    },
);

const passwordTexts = translate(
    'en',
    { locked: 'Password required', unlock: 'Enter the password to open this document.', password: 'Password', rejected: 'Incorrect password', open: 'Open' },
    {
        fa: { locked: 'گذرواژه لازم است', unlock: 'برای باز کردن این سند گذرواژه را وارد کنید.', password: 'گذرواژه', rejected: 'گذرواژه نادرست است', open: 'باز کردن' },
        ar: { locked: 'كلمة المرور مطلوبة', unlock: 'أدخل كلمة المرور لفتح هذا المستند.', password: 'كلمة المرور', rejected: 'كلمة المرور غير صحيحة', open: 'فتح' },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Source = Schema.Struct({ url: Schema.String, enableXfa: Schema.optionalKey(Schema.Boolean) });
const Mode = Schema.TaggedUnion({ Preview: {}, Full: { gestures: Schema.optionalKey(Pdfjs.Gestures) } });
const Saved = Schema.TaggedStruct('Saved', { document: Schema.Uint8Array });
const SaveFailed = Schema.TaggedStruct('SaveFailed', { reason: WebMediaError.fields.reason, message: Schema.String });
const Events = Schema.Union([Pdfjs.Event, Saved, SaveFailed]);
const Engine = Schema.declare((value): value is Effect.Success<ReturnType<typeof Pdfjs.mount>> => Predicate.hasProperty(value, 'dispatch'));
const Secret = Schema.String.pipe(Schema.Redacted);
const FindState = Schema.Struct({ query: FindQuery, status: Pdfjs.FindStatus, matches: Pdfjs.MatchesCount });
const State = Schema.TaggedUnion({ Opening: {}, Locked: { failure: Pdfjs.Event.cases.Failed, draft: Secret, rejected: Schema.Boolean }, Showing: { pageLabels: Pdfjs.Event.cases.Ready.fields.pageLabels, snapshot: Pdfjs.Snapshot } });
const Model = Schema.Struct({ attempt: Schema.Int, engine: Schema.Option(Engine), password: Schema.Option(Secret), state: State, pageText: Schema.Option(Schema.Struct({ text: Schema.String, missing: Schema.Boolean })), pan: Schema.Boolean, find: Schema.Option(FindState), saveFailed: Schema.Boolean });
const Message = UiSchema.TaggedEnum({
    Started: { engine: Engine },
    Received: { event: Events },
    SourceChanged: {},
    Requested: { action: Pdfjs.Action },
    Panned: { pan: Schema.Boolean },
    DownloadPressed: {},
    PageEntered: {},
    PageTyped: { text: Schema.String },
    PageLeft: {},
    PageCommitted: {},
    FindToggled: { open: Schema.Boolean },
    FindChanged: { query: FindQuery },
    FindStepped: { previous: Schema.Boolean },
    PasswordEdited: { draft: Secret },
    PasswordSubmitted: {},
    PasswordDismissed: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const findPage = ({ state, pageText }: typeof Model.Type, locale: Intl.Locale | undefined) =>
    Option.gen(function* () {
        const { pageLabels } = yield* Option.liftPredicate(State.guards.Showing)(state);
        const { text } = yield* pageText;
        const collator = new Intl.Collator(locale, { usage: 'search', sensitivity: 'base' });
        const typedLabel = Digits.fold(text.trim());
        return yield* Array.findFirstIndex(pageLabels, (pageLabel) => collator.compare(Digits.fold(pageLabel), typedLabel) === 0).pipe(
            Option.map(Number.increment),
            Option.orElse(() => Option.filter(readNumber(text), Number.between({ minimum: 1, maximum: pageLabels.length }))),
        );
    });

const requestAction = (action: typeof Pdfjs.Action.Type) => Message.Requested({ action });

const createModel = (attempt: number): typeof Model.Type => ({ attempt, engine: Option.none(), password: Option.none(), state: State.cases.Opening.make({}), pageText: Option.none(), pan: false, find: Option.none(), saveFailed: false });

const emptySearch: typeof FindState.Type = { query: FindQuery.empty, status: 'Pending', matches: { current: 0, total: 0 } };

const FindShortcut = Mount.makeStream('PdfReaderFindShortcut', {}, (node: HTMLElement) => Stream.suspend(() => Shortcuts.stream({ find: { hotkey: 'Mod+F', scope: KeyScope.of(node) } }, { whileModal: true })));

const ReturnFocus = Mount.make('PdfReaderReturnFocus', { beforeCommit: true }, (node: HTMLElement) =>
    Effect.acquireRelease(
        Effect.sync(() => Option.fromNullOr(node.ownerDocument.activeElement)),
        (opener) =>
            Effect.sync(() => {
                const focused = node.ownerDocument.activeElement;
                return opener.pipe(
                    Option.filter((element): element is HTMLElement => element instanceof HTMLElement && element.isConnected && (focused === null || focused === node.ownerDocument.body || node.contains(focused))),
                    Option.map((element) => element.focus()),
                );
            }),
    ).pipe(Effect.andThen(Effect.never), Effect.scoped),
);

const Viewer = Mount.makeStream('PdfReader', { args: { source: Source, page: Schema.Int, mode: Mode, password: Model.fields.password } }, (container: HTMLDivElement, { source, page, mode, password }) =>
    Stream.unwrap(
        Pdfjs.mount(container, { ...source, initialPage: page, initialScale: 'page-fit', password: password.pipe(Option.map(Redacted.value), Option.getOrUndefined), ...Mode.match(mode, { Preview: () => previewOptions, Full: ({ gestures }) => ({ gestures }) }) }).pipe(
            Effect.map((engine) =>
                Stream.concat(
                    Stream.make(Message.Started({ engine })),
                    Stream.map(engine.events, (event) => Message.Received({ event })),
                ),
            ),
            Effect.catchTag('WebMediaError', ({ reason, message }) => Effect.succeed(Stream.make(Message.Received({ event: Pdfjs.Event.cases.Failed.make({ reason, message }) })))),
        ),
    ),
);

const Dispatch = Command.make('PdfReader.Dispatch', { args: { engine: Engine, action: Pdfjs.Action }, mode: 'queue' }, ({ engine, action }) => Effect.as(engine.dispatch(action), Component.noop));

const dispatch = ({ engine }: typeof Model.Type, action: typeof Pdfjs.Action.Type) => Option.toArray(Option.map(engine, (started) => Dispatch.make({ engine: started, action })));

const Save = Command.make('PdfReader.Save', { args: { engine: Engine, url: Schema.String } }, ({ engine, url }) =>
    engine.save.pipe(
        Effect.tap((bytes) => HtmlFiles.download(new File([bytes], getPdfFilenameFromUrl(url), { type: 'application/pdf' }))),
        Effect.map((document) => Message.Received({ event: Saved.make({ document }) })),
        Effect.catchTag('WebMediaError', ({ reason, message }) => Effect.succeed(Message.Received({ event: SaveFailed.make({ reason, message }) }))),
    ),
);

const selectPage = HtmlCommand.Select.make({ ref: PageRef }).pipe(Command.asNoop);

const findAction = (query: FindQuery, kind: 'Find' | 'Refine' | 'Again', previous?: boolean) => Pdfjs.Action.cases.Find.make({ query: query.pattern, options: { caseSensitive: query.has('caseSensitive'), entireWord: query.has('wholeWord'), matchDiacritics: query.has('matchDiacritics') }, kind, previous });

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfReader = Object.assign(
    Html.component({ name: 'PdfReader', props: Schema.Struct({ source: Source, page: Schema.Int, mode: Mode }), model: Model, message: Message, events: Events, slots: ['actions'], reads: { locale: { provider: LocaleProvider, optional: true } }, restore: false }).make({
        init: () => createModel(0),
        onPropsChange: (props, previous) =>
            Match.value(props).pipe(
                Match.when(
                    ({ source, mode }) => source.url !== previous.source.url || mode._tag !== previous.mode._tag,
                    () => Message.SourceChanged(),
                ),
                Match.when(
                    ({ page }) => page !== previous.page,
                    ({ page }) => requestAction(Pdfjs.Action.cases.GoToPage.make({ page })),
                ),
                Match.orElse(() => undefined),
            ),
        update: {
            Started: ($, { engine }) => $.evolve({ engine: Option.some(engine) }),
            Received: ($, { event }) =>
                Match.valueTags(event, {
                    Ready: ({ pageLabels, snapshot }) => $.evolve({ state: State.cases.Showing.make({ pageLabels, snapshot }) }).emit(event),
                    ViewChanged: ({ snapshot }) => $.evolve({ state: (state) => (State.guards.Showing(state) ? State.cases.Showing.make({ pageLabels: state.pageLabels, snapshot }) : state) }).emit(event),
                    FindUpdated: ({ matchesCount, progress }) => $.evolve({ find: Option.map((current) => (progress === undefined || progress.query === current.query.pattern ? { ...current, matches: matchesCount, status: progress?.status ?? current.status } : current)) }).emit(event),
                    PageRendered: () => $.emit(event),
                    Saved: () => $.emit(event),
                    SaveFailed: () => $.evolve({ saveFailed: true }).emit(event),
                    Failed: (failure) =>
                        Mode.guards.Full($.props.mode) && WebMediaError.fields.reason.isAnyOf(['PasswordRequired', 'PasswordRejected'])(failure.reason)
                            ? $.evolve({ state: State.cases.Locked.make({ failure, draft: Redacted.make(''), rejected: WebMediaError.fields.reason.guards.PasswordRejected(failure.reason) }) })
                            : $.evolve({ state: State.cases.Opening.make({}) }).emit(event),
                }),
            SourceChanged: ($) => $.set(createModel($.model.attempt + 1)),
            Requested: ($, { action }) => $.evolve({ pageText: Option.none() }).run(...dispatch($.model, action)),
            Panned: ($, { pan }) => $.evolve({ pan }).run(...dispatch($.model, Pdfjs.Action.cases.SetPan.make({ pan }))),
            DownloadPressed: ($) => $.evolve({ saveFailed: false }).run(...Option.toArray(Option.map($.model.engine, (engine) => Save.make({ engine, url: $.props.source.url })))),
            PageEntered: ($) => $.run(selectPage),
            PageTyped: ($, { text }) => $.evolve({ pageText: Option.some({ text, missing: false }) }),
            PageLeft: ($) => $.evolve({ pageText: Option.none() }),
            PageCommitted: ($) => Option.match(findPage($.model, $.reads.locale), { onNone: () => $.evolve({ pageText: Option.map(({ text }) => ({ text, missing: true })) }).run(selectPage), onSome: (page) => $.evolve({ pageText: Option.none() }).run(...dispatch($.model, Pdfjs.Action.cases.GoToPage.make({ page }))) }),
            FindToggled: ($, { open }) => (open ? $.evolve({ find: Option.orElseSome(() => emptySearch) }) : $.evolve({ find: Option.none() }).run(...dispatch($.model, Pdfjs.Action.cases.CloseFind.make({})))),
            FindChanged: ($, { query }) =>
                Option.match($.model.find, {
                    onNone: () => $.model,
                    onSome: (current) => {
                        const next = { ...current, query, status: 'Pending' as const };
                        return $.evolve({ find: Option.some(next) }).run(...dispatch($.model, findAction(query, current.query.pattern === query.pattern ? 'Refine' : 'Find')));
                    },
                }),
            FindStepped: ($, { previous }) => Option.match($.model.find, { onNone: () => $.model, onSome: (current) => $.run(...dispatch($.model, findAction(current.query, 'Again', previous))) }),
            PasswordEdited: ($, { draft }) => $.evolve({ state: (state) => (State.guards.Locked(state) ? State.cases.Locked.make({ ...state, draft }) : state) }),
            PasswordSubmitted: ($) => State.matchOrElse($.model.state, { Locked: ({ failure, draft }) => $.evolve({ attempt: $.model.attempt + 1, password: Option.some(draft), state: State.cases.Locked.make({ failure, draft: Redacted.make(''), rejected: false }) }) }, () => $.model),
            PasswordDismissed: ($) => (State.guards.Locked($.model.state) ? $.evolve({ state: State.cases.Opening.make({}) }).emit($.model.state.failure) : $.model),
        },
        view: (h, model) => {
            const { source, page, mode } = h.props;
            const text = { ...toolTexts(h.reads.locale), ...documentTexts(h.reads.locale), ...passwordTexts(h.reads.locale) };
            const isFull = Mode.guards.Full(mode);
            const locked = Option.liftPredicate(State.guards.Locked)(model.state);
            const isPageMissing = Option.exists(model.pageText, ({ missing }) => missing);
            return h.div.attrs({ class: 'part-PdfReader-root', inert: isFull ? undefined : '' }).children(
                isFull
                    ? [
                          h.div.class('part-PdfReader-header').children(
                              State.matchOrElse(
                                  model.state,
                                  {
                                      Showing: ({ pageLabels, snapshot }) => {
                                          const count = pageLabels.length;
                                          const current = snapshot.currentPageNumber;
                                          const currentLabel = formatPageLabel(
                                              Option.getOrElse(Array.get(pageLabels, current - 1), () => `${current}`),
                                              Format.of(h.reads.locale ?? text.locale),
                                          );
                                          const pageText = Option.match(model.pageText, { onNone: () => currentLabel, onSome: ({ text: typedText }) => typedText });
                                          const goToPage = (target: number) => requestAction(Pdfjs.Action.cases.GoToPage.make({ page: target }));
                                          const describeAction = <const Id extends string>(id: Id, icon: IconNode, name: string) => ({ id, label: name, leading: Icon(h, icon), shape: 'square' as const });
                                          return ActionToolbar(h, {
                                              key: 'toolbar',
                                              label: text.tools,
                                              actions: [
                                                  { ...describeAction('zoom-out', Minus, text.zoomOut), message: requestAction(Pdfjs.Action.cases.StepScale.make({ delta: -1 })) },
                                                  ...fitScales.map((fit) => ({ id: fit, label: text[fit], group: { label: text.fit, choice: 'one' as const }, checked: fit === snapshot.currentScaleValue, message: requestAction(Pdfjs.Action.cases.SetScale.make({ value: fit })) })),
                                                  { ...describeAction('zoom-in', Plus, text.zoomIn), message: requestAction(Pdfjs.Action.cases.StepScale.make({ delta: 1 })) },
                                                  { ...describeAction('rotate', RotateCw, text.rotate), collapse: 'menu' as const, message: requestAction(Pdfjs.Action.cases.Rotate.make({})) },
                                                  { ...describeAction('pan', Hand, text.pan), collapse: 'menu' as const, checked: model.pan, message: Message.Panned({ pan: !model.pan }) },
                                                  ...(snapshot.annotationEditorMode === 'Disabled'
                                                      ? []
                                                      : Struct.keys(editorIcons).map((editor) => ({
                                                            ...describeAction(editor, editorIcons[editor], text[editor]),
                                                            collapse: 'menu' as const,
                                                            group: { label: text.annotate, choice: 'none-or-one' as const },
                                                            checked: editor === snapshot.annotationEditorMode,
                                                            message: requestAction(Pdfjs.Action.cases.SetEditor.make({ editor: editor === snapshot.annotationEditorMode ? 'None' : editor })),
                                                        }))),
                                                  { ...describeAction('find', Search, text.find), shortcut: 'Mod+F' as const, checked: Option.isSome(model.find), message: Message.FindToggled({ open: Option.isNone(model.find) }) },
                                                  { ...describeAction('download', Download, text.download), collapse: 'menu' as const, result: h.isRunning(Save) ? AsyncResult.initial(true) : undefined, message: Message.DownloadPressed() },
                                              ],
                                              trailing: (field) =>
                                                  h.label.class('part-PdfReader-page').children(
                                                      h.span(text.page),
                                                      Input(h, {
                                                          element: decorate(field, 'inputGroup', { size: 's' })
                                                              .ref(PageRef)
                                                              .attrs({
                                                                  role: 'spinbutton',
                                                                  'aria-valuenow': `${current}`,
                                                                  'aria-valuemin': '1',
                                                                  'aria-valuemax': `${count}`,
                                                                  'aria-valuetext': currentLabel,
                                                                  'aria-invalid': isPageMissing ? 'true' : undefined,
                                                                  size: `${Array.max(Array.map(pageLabels, String.length), Number.Order)}`,
                                                                  autocomplete: 'off',
                                                                  enterkeyhint: 'go',
                                                              }),
                                                          props: { value: pageText },
                                                          onUpdate: ({ value }) => Message.PageTyped({ text: value }),
                                                      })
                                                          .on('focus', Message.PageEntered())
                                                          .on('mouseup', () => (Option.isNone(model.pageText) ? Message.PageEntered() : undefined), { preventDefault: true })
                                                          .on('blur', Message.PageLeft())
                                                          .on(
                                                              'keydown',
                                                              HtmlKeyboard.shortcuts([
                                                                  ...Record.collect(pageSteps, (key, delta) => ({ key, whileTyping: true, message: goToPage(current + delta) })),
                                                                  { key: 'Home', whileTyping: true, message: goToPage(1) },
                                                                  { key: 'End', whileTyping: true, message: goToPage(count) },
                                                                  { key: 'Enter', whileTyping: true, message: Message.PageCommitted() },
                                                                  ...(Option.isSome(model.pageText) ? [{ key: 'Escape', whileTyping: true, message: Message.PageLeft() }] : []),
                                                              ]),
                                                              { preventDefault: true },
                                                          ),
                                                      h.span(text.pages(count)),
                                                  ),
                                          });
                                      },
                                  },
                                  () => undefined,
                              ),
                              h.slots.actions,
                          ),
                          model.saveFailed ? Notice<typeof Message.Type>(h, { tone: 'danger', label: text.saveFailed }) : undefined,
                          isPageMissing ? Notice<typeof Message.Type>(h, { tone: 'danger', label: text.missingPage }) : undefined,
                          State.guards.Showing(model.state) && Option.isNone(model.find)
                              ? h.span
                                    .key('find-shortcut')
                                    .attr('hidden', '')
                                    .onMount(FindShortcut().pipe(Mount.map(() => Message.FindToggled({ open: true }))))
                              : undefined,
                          model.find.pipe(
                              Option.map(({ query, status, matches }) =>
                                  h.div
                                      .key('find')
                                      .class('part-PdfReader-find')
                                      .onMount(ReturnFocus())
                                      .children(
                                          FindBar(h, {
                                              query,
                                              source: { count: matches.total, activeIndex: matches.current > 0 ? matches.current - 1 : null, isSearching: status === 'Pending' },
                                              options: ['caseSensitive', 'wholeWord', 'matchDiacritics'],
                                              onUpdate: (next) => Message.FindChanged({ query: next }),
                                              onStep: (direction) => Message.FindStepped({ previous: direction < 0 }),
                                              onClose: Message.FindToggled({ open: false }),
                                          }),
                                      ),
                              ),
                              Option.getOrUndefined,
                          ),
                      ]
                    : undefined,
                h.div.class('part-PdfReader-body').children(
                    h.div
                        .key(`viewport-${model.attempt}`)
                        .attrs({ class: 'part-PdfReader-viewport', 'data-pan': model.pan ? '' : undefined, role: isFull ? 'region' : undefined, 'aria-label': isFull ? text.document : undefined, tabindex: isFull ? '0' : undefined })
                        .on('dblclick', () => (model.pan ? requestAction(Pdfjs.Action.cases.StepScale.make({ delta: 1 })) : undefined))
                        .onMount(Viewer({ source, page, mode, password: model.password }))
                        .children(h.div.class('pdfViewer')),
                ),
                isFull
                    ? OverlayDialog(h, {
                          key: 'password',
                          open: Option.isSome(locked),
                          title: text.locked,
                          description: text.unlock,
                          onOpen: () => Message.PasswordDismissed(),
                          children: () =>
                              h.form
                                  .on('submit', Message.PasswordSubmitted(), { preventDefault: true })
                                  .children(
                                      InputText(h, {
                                          key: 'password',
                                          label: text.password,
                                          type: 'password',
                                          reveal: true,
                                          required: true,
                                          value: Option.match(locked, { onNone: () => Redacted.make(''), onSome: ({ draft }) => draft }),
                                          errors: Option.exists(locked, ({ rejected }) => rejected) ? [text.rejected] : [],
                                          onUpdate: (draft) => Message.PasswordEdited({ draft }),
                                      }),
                                      decorate(h.div, 'stack', { axis: 'inline', justify: 'end' }).children(decorate(h.button, 'button', { tone: 'accent', variant: 'solid' }).attr('type', 'submit').children(text.open)),
                                  ),
                      })
                    : undefined,
            );
        },
    }),
    { Mode, Source, Saved, SaveFailed, Events },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfReader };
