import { Digits } from '@rasm/intl/digits';
import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { decorate } from '@rasm/web-ui/decorate';
import { Icon } from '@rasm/web-ui/display/icon';
import { FindBar } from '@rasm/web-ui/input/find-bar';
import { FindQuery } from '@rasm/web-ui/input/find-query';
import { InputText } from '@rasm/web-ui/input/text';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { Array, Effect, Function, flow, Match, Number, Option, Predicate, Record, Redacted, Schema, Stream, String, Struct } from 'effect';
import { Command, Component, Mount, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlFiles, HtmlKeyboard } from 'effect/ui/html';
import { Button, Input, Toggle, ToggleGroup, Toolbar } from 'effect/ui/kit';
import { Download, Hand, Highlighter, type IconNode, Minus, PenLine, Plus, RotateCw, Search, Type } from 'lucide';
import { AnnotationEditorType, AnnotationMode, getPdfFilenameFromUrl } from 'pdfjs-dist/legacy/build/pdf.mjs';
import { ScrollMode, SpreadMode } from 'pdfjs-dist/legacy/web/pdf_viewer.mjs';
import { WebMediaError } from '#/errors';
import { Pdfjs } from '#/view/pdf/pdfjs';

// --- [VALUES] --------------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

const fits = ['page-fit', 'page-width'] as const satisfies readonly (typeof Pdfjs.ScaleValue.Type)[];

const tools = { Highlight: Highlighter, Text: Type, Drawing: PenLine } as const satisfies Partial<Record<typeof Pdfjs.Editor.Type, IconNode>>;

const steps = { ArrowUp: 1, ArrowDown: -1, PageUp: 10, PageDown: -10 } as const;

const preview = { disableStream: true, disableAutoFetch: true, removePageBorders: true, annotationEditorMode: AnnotationEditorType.DISABLE, annotationMode: AnnotationMode.ENABLE, text: 'Off', scrollMode: ScrollMode.PAGE, spreadMode: SpreadMode.NONE } as const;

const ViewportRef = Html.ref('PdfReaderViewport', 'div');

const PageRef = Html.ref('PdfReaderPage', 'input');

const readNumber = Schema.decodeOption(Digits.Numeral);

const label = (written: string, format: Format) => Option.match(readNumber(written), { onNone: () => written, onSome: (page) => format.number(page, { useGrouping: false }) });

const messages = translate(
    'en',
    {
        tools: 'Document tools',
        zoomOut: 'Zoom out',
        zoomIn: 'Zoom in',
        fit: 'Fit',
        'page-fit': 'Fit page',
        'page-width': 'Fit width',
        rotate: 'Rotate',
        pan: 'Pan',
        annotate: 'Annotate',
        Highlight: 'Highlight',
        Text: 'Text',
        Drawing: 'Draw',
        find: 'Find',
        download: 'Download',
        page: 'Page',
        pages: (count: number, format: Format) => `of ${format.number(count)}`,
        label,
        missingPage: 'No such page',
        saveFailed: 'Download failed',
        document: 'Document',
        locked: 'Password required',
        unlock: 'Enter the password to open this document.',
        password: 'Password',
        rejected: 'Incorrect password',
        open: 'Open',
    },
    {
        fa: {
            tools: 'ابزارهای سند',
            zoomOut: 'کوچک‌نمایی',
            zoomIn: 'بزرگ‌نمایی بیشتر',
            fit: 'اندازه',
            'page-fit': 'اندازهٔ صفحه',
            'page-width': 'اندازهٔ عرض',
            rotate: 'چرخش',
            pan: 'جابه‌جایی',
            annotate: 'حاشیه‌نویسی',
            Highlight: 'برجسته‌سازی',
            Text: 'متن',
            Drawing: 'طراحی',
            find: 'جست‌وجو',
            download: 'بارگیری',
            page: 'صفحه',
            pages: (count, format) => `از ${format.number(count)}`,
            label,
            missingPage: 'چنین صفحه‌ای نیست',
            saveFailed: 'بارگیری انجام نشد',
            document: 'سند',
            locked: 'گذرواژه لازم است',
            unlock: 'برای باز کردن این سند گذرواژه را وارد کنید.',
            password: 'گذرواژه',
            rejected: 'گذرواژه نادرست است',
            open: 'باز کردن',
        },
        ar: {
            tools: 'أدوات المستند',
            zoomOut: 'تصغير',
            zoomIn: 'تكبير',
            fit: 'ملاءمة',
            'page-fit': 'ملاءمة الصفحة',
            'page-width': 'ملاءمة العرض',
            rotate: 'تدوير',
            pan: 'تحريك',
            annotate: 'إضافة تعليقات',
            Highlight: 'تمييز',
            Text: 'نص',
            Drawing: 'رسم',
            find: 'بحث',
            download: 'تنزيل',
            page: 'الصفحة',
            pages: (count, format) => `من ${format.number(count)}`,
            label,
            missingPage: 'لا توجد صفحة كهذه',
            saveFailed: 'تعذّر التنزيل',
            document: 'المستند',
            locked: 'كلمة المرور مطلوبة',
            unlock: 'أدخل كلمة المرور لفتح هذا المستند.',
            password: 'كلمة المرور',
            rejected: 'كلمة المرور غير صحيحة',
            open: 'فتح',
        },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Source = Schema.Struct({ url: Schema.String, enableXfa: Schema.optionalKey(Schema.Boolean) });
const Mode = Schema.TaggedUnion({ Preview: {}, Full: { gestures: Schema.optionalKey(Pdfjs.Gestures) } });
const Saved = Schema.TaggedStruct('Saved', { document: Schema.Uint8Array });
const SaveFailed = Schema.TaggedStruct('SaveFailed', { reason: WebMediaError.fields.reason, message: Schema.String });
const Events = Schema.Union([Pdfjs.Event, Saved, SaveFailed]);
const Secret = Schema.String.pipe(Schema.Redacted);
const FindState = Schema.Struct({ query: FindQuery, status: Pdfjs.FindStatus, matches: Pdfjs.MatchesCount });
const State = Schema.TaggedUnion({ Opening: {}, Locked: { failure: Pdfjs.Event.cases.Failed, draft: Secret }, Unlocking: { failure: Pdfjs.Event.cases.Failed }, Showing: { pageLabels: Pdfjs.Event.cases.Ready.fields.pageLabels, snapshot: Pdfjs.Snapshot } });
const Model = Schema.Struct({ attempt: Schema.Int, password: Schema.Option(Secret), state: State, pageText: Schema.Option(Schema.Struct({ text: Schema.String, missing: Schema.Boolean })), pan: Schema.Boolean, find: Schema.Option(FindState), saveFailed: Schema.Boolean });
const Message = UiSchema.TaggedEnum({
    Received: { event: Events },
    SourceChanged: {},
    Requested: { action: Pdfjs.Action },
    Panned: { pan: Schema.Boolean },
    DownloadPressed: {},
    PageEntered: {},
    PageTyped: { text: Schema.String },
    PageLeft: {},
    PageCommitted: { page: Schema.Option(Schema.Int) },
    FindToggled: { open: Schema.Boolean },
    FindChanged: { query: FindQuery },
    FindStepped: { previous: Schema.Boolean },
    PasswordEdited: { draft: Secret },
    PasswordSubmitted: {},
    PasswordDismissed: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFit = Schema.is(Schema.Literals(fits));
const isTool = Schema.is(Schema.Literals(Struct.keys(tools)));

const collator = Function.memoize((locale: Intl.Locale) => new Intl.Collator(locale, { usage: 'search', sensitivity: 'base' }));

const findPage = (pageLabels: readonly string[], typed: string, locale: Intl.Locale) =>
    Array.findFirstIndex(pageLabels, (candidate) => collator(locale).compare(Digits.fold(candidate), Digits.fold(typed.trim())) === 0).pipe(
        Option.map(Number.increment),
        Option.orElse(() => Option.filter(readNumber(typed), Number.between({ minimum: 1, maximum: pageLabels.length }))),
    );

const request = (action: typeof Pdfjs.Action.Type) => Message.Requested({ action });

const opening = (attempt: number): typeof Model.Type => ({ attempt, password: Option.none(), state: State.cases.Opening.make({}), pageText: Option.none(), pan: false, find: Option.none(), saveFailed: false });

const unasked: typeof FindState.Type = { query: FindQuery.empty, status: 'Pending', matches: { current: 0, total: 0 } };

const asksPassword = Predicate.or(WebMediaError.fields.reason.guards.PasswordRequired, WebMediaError.fields.reason.guards.PasswordRejected);

const prompting = Predicate.or(State.guards.Locked, State.guards.Unlocking);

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

const engines = new WeakMap<Element, Effect.Success<ReturnType<typeof Pdfjs.mount>>>();

const Viewing = Mount.makeStream('PdfReader', { args: { source: Source, page: Schema.Int, mode: Mode, password: Model.fields.password } }, (container: HTMLDivElement, { source, page, mode, password }) =>
    Stream.unwrap(
        Pdfjs.mount(container, { ...source, initialPage: page, initialScale: 'page-fit', password: password.pipe(Option.map(Redacted.value), Option.getOrUndefined), ...Mode.match(mode, { Preview: () => preview, Full: ({ gestures }) => ({ gestures }) }) }).pipe(
            Effect.tap((engine) =>
                Effect.acquireRelease(
                    Effect.sync(() => engines.set(container, engine)),
                    () => Effect.sync(() => engines.delete(container)),
                ),
            ),
            Effect.map(({ events }) => events),
            Effect.catchTag('WebMediaError', ({ reason, message }) => Effect.succeed(Stream.make(Pdfjs.Event.cases.Failed.make({ reason, message })))),
        ),
    ),
);

const withEngine = <A, E>(run: (engine: Effect.Success<ReturnType<typeof Pdfjs.mount>>) => Effect.Effect<A, E>) =>
    Renderer.Refs.use((refs) => refs.lookup(ViewportRef)).pipe(
        Effect.flatMap(
            flow(
                Option.flatMapNullishOr((node) => engines.get(node)),
                Option.map(run),
                Effect.transposeOption,
            ),
        ),
    );

const Dispatch = Command.make('PdfReader.Dispatch', { args: { action: Pdfjs.Action }, mode: 'queue' }, ({ action }) => withEngine(({ dispatch }) => dispatch(action)).pipe(Effect.as(Component.noop)));

const Save = Command.make('PdfReader.Save', { args: { url: Schema.String } }, ({ url }) =>
    withEngine(({ save }) => Effect.tap(save, (bytes) => HtmlFiles.download(new File([bytes], getPdfFilenameFromUrl(url), { type: 'application/pdf' })))).pipe(
        Effect.map(Option.match({ onNone: () => Component.noop, onSome: (document) => Message.Received({ event: Saved.make({ document }) }) })),
        Effect.catchTag('WebMediaError', ({ reason, message }) => Effect.succeed(Message.Received({ event: SaveFailed.make({ reason, message }) }))),
    ),
);

const selectPage = HtmlCommand.Select.make({ ref: PageRef }).pipe(Command.asNoop);

const search = ({ query }: typeof FindState.Type, kind: 'Find' | 'Refine' | 'Again', previous?: boolean) =>
    Dispatch.make({ action: Pdfjs.Action.cases.Find.make({ query: query.pattern, options: { caseSensitive: query.has('caseSensitive'), entireWord: query.has('wholeWord'), matchDiacritics: query.has('matchDiacritics') }, kind, previous }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfReader = Object.assign(
    Html.component({ name: 'PdfReader', props: Schema.Struct({ source: Source, page: Schema.Int, mode: Mode }), model: Model, message: Message, events: Events, slots: ['actions'], reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
        init: () => opening(0),
        onPropsChange: (props, previous) =>
            Match.value(props).pipe(
                Match.when(
                    ({ source }) => source.url !== previous.source.url,
                    () => Message.SourceChanged(),
                ),
                Match.when(
                    ({ page }) => page !== previous.page,
                    ({ page }) => request(Pdfjs.Action.cases.GoToPage.make({ page })),
                ),
                Match.orElse(() => undefined),
            ),
        update: {
            Received: ($, { event }) =>
                Match.valueTags(event, {
                    Ready: ({ pageLabels, snapshot }) => $.evolve({ state: State.cases.Showing.make({ pageLabels, snapshot }) }).emit(event),
                    ViewChanged: ({ snapshot }) => $.evolve({ state: (state) => (State.guards.Showing(state) ? State.cases.Showing.make({ pageLabels: state.pageLabels, snapshot }) : state) }).emit(event),
                    FindUpdated: ({ matchesCount, progress }) => $.evolve({ find: Option.map((held) => (progress === undefined || progress.query === held.query.pattern ? { ...held, matches: matchesCount, status: progress?.status ?? held.status } : held)) }).emit(event),
                    PageRendered: () => $.emit(event),
                    Saved: () => $.emit(event),
                    SaveFailed: () => $.evolve({ saveFailed: true }).emit(event),
                    Failed: (failure) => (Mode.guards.Full($.props.mode) && asksPassword(failure.reason) ? $.evolve({ state: State.cases.Locked.make({ failure, draft: Redacted.make('') }) }) : $.evolve({ state: State.cases.Opening.make({}) }).emit(event)),
                }),
            SourceChanged: ($) => $.set(opening($.model.attempt + 1)),
            Requested: ($, { action }) => $.evolve({ pageText: Option.none() }).run(Dispatch.make({ action })),
            Panned: ($, { pan }) => $.evolve({ pan }).run(Dispatch.make({ action: Pdfjs.Action.cases.SetPan.make({ pan }) })),
            DownloadPressed: ($) => $.evolve({ saveFailed: false }).run(Save.make({ url: $.props.source.url })),
            PageEntered: ($) => $.run(selectPage),
            PageTyped: ($, { text }) => $.evolve({ pageText: Option.some({ text, missing: false }) }),
            PageLeft: ($) => $.evolve({ pageText: Option.none() }),
            PageCommitted: ($, { page }) => Option.match(page, { onNone: () => $.evolve({ pageText: Option.map(({ text }) => ({ text, missing: true })) }).run(selectPage), onSome: (target) => $.evolve({ pageText: Option.none() }).run(Dispatch.make({ action: Pdfjs.Action.cases.GoToPage.make({ page: target }) })) }),
            FindToggled: ($, { open }) => (open ? $.evolve({ find: Option.orElseSome(() => unasked) }) : $.evolve({ find: Option.none() }).run(Dispatch.make({ action: Pdfjs.Action.cases.CloseFind.make({}) }))),
            FindChanged: ($, { query }) =>
                Option.match($.model.find, {
                    onNone: () => $.model,
                    onSome: (held) => {
                        const next = { ...held, query, status: 'Pending' as const };
                        return $.evolve({ find: Option.some(next) }).run(search(next, held.query.pattern === query.pattern ? 'Refine' : 'Find'));
                    },
                }),
            FindStepped: ($, { previous }) => Option.match($.model.find, { onNone: () => $.model, onSome: (held) => $.run(search(held, 'Again', previous)) }),
            PasswordEdited: ($, { draft }) => $.evolve({ state: (state) => (State.guards.Locked(state) ? State.cases.Locked.make({ failure: state.failure, draft }) : state) }),
            PasswordSubmitted: ($) => State.matchOrElse($.model.state, { Locked: ({ failure, draft }) => $.evolve({ attempt: $.model.attempt + 1, password: Option.some(draft), state: State.cases.Unlocking.make({ failure }) }) }, () => $.model),
            PasswordDismissed: ($) => (prompting($.model.state) ? $.evolve({ state: State.cases.Opening.make({}) }).emit($.model.state.failure) : $.model),
        },
        view: (h, model) => {
            const { source, page, mode } = h.props;
            const locale = h.reads.locale ?? undetermined;
            const text = messages(locale);
            const full = Mode.guards.Full(mode);
            const locked = State.matchOrElse(model.state, { Locked: ({ failure, draft }) => Option.some({ rejected: WebMediaError.fields.reason.guards.PasswordRejected(failure.reason), draft }), Unlocking: () => Option.some({ rejected: false, draft: Redacted.make('') }) }, () => Option.none());
            const missing = Option.exists(model.pageText, (typed) => typed.missing);
            const saving = h.isRunning(Save);
            const refused = [...(model.saveFailed ? [text.saveFailed] : []), ...(missing ? [text.missingPage] : [])];
            return h.div.attrs({ part: 'PdfReader-root', 'data-mode': Mode.match(mode, { Preview: () => 'preview', Full: () => 'full' }), inert: full ? undefined : '' }).children(
                full
                    ? [
                          h.div.attr('part', 'PdfReader-header').children(
                              State.matchOrElse(
                                  model.state,
                                  {
                                      Showing: ({ pageLabels, snapshot }) => {
                                          const count = pageLabels.length;
                                          const current = snapshot.currentPageNumber;
                                          const shown = text.label(Option.getOrElse(Array.get(pageLabels, current - 1), () => `${current}`));
                                          const typed = Option.match(model.pageText, { onNone: () => shown, onSome: (entry) => entry.text });
                                          const go = (target: number) => request(Pdfjs.Action.cases.GoToPage.make({ page: Number.clamp(target, { minimum: 1, maximum: count }) }));
                                          const editing = snapshot.annotationEditorMode !== 'Disabled';
                                          return Toolbar(h, {
                                              key: 'toolbar',
                                              props: { items: ['zoom-out', ...fits, 'zoom-in', 'rotate', 'pan', ...(editing ? Struct.keys(tools) : []), 'find', 'download', 'page'].map((value) => ({ value })) },
                                              view: (toolbar) => {
                                                  const pressing = ({ value, name, icon, message, busy = false }: { readonly value: string; readonly name: string; readonly icon: IconNode; readonly message: typeof Message.Type; readonly busy?: boolean }) =>
                                                      Button(h, { element: toolbar.button({ element: h.button.key(value), value }), props: { disabled: busy, focusableWhenDisabled: true }, onPress: message })
                                                          .attrs({ 'aria-label': name, title: name, 'aria-busy': busy ? 'true' : undefined })
                                                          .children(Icon(h, icon));
                                                  return toolbar
                                                      .root(h.div)
                                                      .attrs({ 'aria-label': text.tools, part: 'PdfReader-toolbar' })
                                                      .children(
                                                          pressing({ value: 'zoom-out', name: text.zoomOut, icon: Minus, message: request(Pdfjs.Action.cases.StepScale.make({ delta: -1 })) }),
                                                          ToggleGroup(h, {
                                                              key: 'fit',
                                                              props: { value: fits.filter((fit) => fit === snapshot.currentScaleValue), items: fits.map((value) => ({ value })) },
                                                              onEmit: ({ value }) =>
                                                                  Array.head(value).pipe(
                                                                      Option.filter(isFit),
                                                                      Option.map((fit) => request(Pdfjs.Action.cases.SetScale.make({ value: fit }))),
                                                                      Option.getOrUndefined,
                                                                  ),
                                                              view: (group) => group.root(h.div.attr('aria-label', text.fit)).children(fits.map((fit) => toolbar.button({ element: group.item({ element: h.button.key(fit), value: fit }), value: fit }).children(text[fit]))),
                                                          }),
                                                          pressing({ value: 'zoom-in', name: text.zoomIn, icon: Plus, message: request(Pdfjs.Action.cases.StepScale.make({ delta: 1 })) }),
                                                          pressing({ value: 'rotate', name: text.rotate, icon: RotateCw, message: request(Pdfjs.Action.cases.Rotate.make({})) }),
                                                          Toggle(h, { element: toolbar.button({ element: h.button.key('pan'), value: 'pan' }), props: { pressed: model.pan }, onToggle: ({ pressed }) => Message.Panned({ pan: pressed }) })
                                                              .attrs({ 'aria-label': text.pan, title: text.pan })
                                                              .children(Icon(h, Hand)),
                                                          editing
                                                              ? ToggleGroup(h, {
                                                                    key: 'annotate',
                                                                    props: { value: Struct.keys(tools).filter((tool) => tool === snapshot.annotationEditorMode), items: Struct.keys(tools).map((value) => ({ value })) },
                                                                    onEmit: ({ value }) =>
                                                                        request(
                                                                            Pdfjs.Action.cases.SetEditor.make({
                                                                                editor: Array.head(value).pipe(
                                                                                    Option.filter(isTool),
                                                                                    Option.getOrElse(() => 'None' as const),
                                                                                ),
                                                                            }),
                                                                        ),
                                                                    view: (group) =>
                                                                        group.root(h.div.attr('aria-label', text.annotate)).children(
                                                                            Struct.keys(tools).map((tool) =>
                                                                                toolbar
                                                                                    .button({ element: group.item({ element: h.button.key(tool), value: tool }), value: tool })
                                                                                    .attrs({ 'aria-label': text[tool], title: text[tool] })
                                                                                    .children(Icon(h, tools[tool])),
                                                                            ),
                                                                        ),
                                                                })
                                                              : undefined,
                                                          Toggle(h, { element: toolbar.button({ element: h.button.key('find'), value: 'find' }), props: { pressed: Option.isSome(model.find) }, onToggle: ({ pressed }) => Message.FindToggled({ open: pressed }) })
                                                              .attrs({ 'aria-label': text.find, title: text.find, 'aria-keyshortcuts': 'Control+F Meta+F' })
                                                              .children(Icon(h, Search)),
                                                          pressing({ value: 'download', name: text.download, icon: Download, message: Message.DownloadPressed(), busy: saving }),
                                                          h.label.attr('part', 'PdfReader-page').children(
                                                              h.span(text.page),
                                                              Input(h, {
                                                                  element: toolbar.input({
                                                                      element: h.input
                                                                          .key('page')
                                                                          .ref(PageRef)
                                                                          .attrs({
                                                                              'data-field-control': '',
                                                                              role: 'spinbutton',
                                                                              'aria-valuenow': `${current}`,
                                                                              'aria-valuemin': '1',
                                                                              'aria-valuemax': `${count}`,
                                                                              'aria-valuetext': shown,
                                                                              'aria-invalid': missing ? 'true' : undefined,
                                                                              size: `${Array.max(Array.map(pageLabels, String.length), Number.Order)}`,
                                                                              autocomplete: 'off',
                                                                              enterkeyhint: 'go',
                                                                          }),
                                                                      value: 'page',
                                                                  }),
                                                                  props: { value: typed },
                                                                  onUpdate: ({ value }) => Message.PageTyped({ text: value }),
                                                              })
                                                                  .on('focus', Message.PageEntered())
                                                                  .on('mouseup', () => (Option.isNone(model.pageText) ? Message.PageEntered() : undefined), { preventDefault: true })
                                                                  .on('blur', Message.PageLeft())
                                                                  .on(
                                                                      'keydown',
                                                                      HtmlKeyboard.shortcuts([
                                                                          ...Record.collect(steps, (key, delta) => ({ key, whileTyping: true, message: go(current + delta) })),
                                                                          { key: 'Home', whileTyping: true, message: go(1) },
                                                                          { key: 'End', whileTyping: true, message: go(count) },
                                                                          { key: 'Enter', whileTyping: true, message: Message.PageCommitted({ page: findPage(pageLabels, typed, locale) }) },
                                                                          ...(Option.isSome(model.pageText) ? [{ key: 'Escape', whileTyping: true, message: Message.PageLeft() }] : []),
                                                                      ]),
                                                                      { preventDefault: true },
                                                                  ),
                                                              h.span(text.pages(count)),
                                                          ),
                                                      );
                                              },
                                          });
                                      },
                                  },
                                  () => undefined,
                              ),
                              h.slots.actions,
                          ),
                          h.div.attrs({ role: 'alert', part: 'PdfReader-alert' }).children(refused.map((reason) => h.p.key(reason).children(reason))),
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
                                      .attr('part', 'PdfReader-find')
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
                h.div.attr('part', 'PdfReader-body').children(
                    h.div
                        .key(`viewport-${model.attempt}`)
                        .ref(ViewportRef)
                        .attrs({ part: 'PdfReader-viewport', 'data-pan': model.pan ? '' : undefined, role: full ? 'region' : undefined, 'aria-label': full ? text.document : undefined, tabindex: full ? '0' : undefined })
                        .on('dblclick', () => (model.pan ? request(Pdfjs.Action.cases.StepScale.make({ delta: 1 })) : undefined))
                        .onMount(Viewing({ source, page, mode, password: model.password }).pipe(Mount.map((event) => Message.Received({ event }))))
                        .children(h.div.class('pdfViewer')),
                ),
                full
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
