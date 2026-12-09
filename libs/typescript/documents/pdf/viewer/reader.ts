import { Icon } from '@rasm/web-ui/display/icon';
import { Field } from '@rasm/web-ui/form/field';
import { Messages } from '@rasm/web-ui/messages';
import { Dialog } from '@rasm/web-ui/overlay/dialog';
import { Array, Effect, Filter, Function, Match, Number, Option, Predicate, Queue, Record, Redacted, Schema, Stream, String, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard, HtmlSubscription } from 'effect/ui/html';
import { Button, Dismissal, Input, Toggle, ToggleGroup, Toolbar } from 'effect/ui/kit';
import { ChevronDown, ChevronUp, Download, Hand, Highlighter, type IconNode, Minus, PenLine, Plus, RotateCw, Search, Type } from 'lucide';
import { AnnotationEditorType, AnnotationMode, getPdfFilenameFromUrl } from 'pdfjs-dist';
import { DownloadManager, ScrollMode, SpreadMode } from 'pdfjs-dist/web/pdf_viewer.mjs';
import { PdfError } from '#/errors';
import { Pdfjs } from '#/viewer/pdfjs';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

const fits = ['page-fit', 'page-width'] as const satisfies readonly (typeof Pdfjs.ScaleValue.Type)[];

const tools = { Highlight: Highlighter, Text: Type, Drawing: PenLine } as const satisfies Partial<Record<typeof Pdfjs.Editor.Type, IconNode>>;

const steps = { ArrowUp: 1, ArrowDown: -1, PageUp: 10, PageDown: -10 } as const;

const preview = {
    disableStream: true,
    disableAutoFetch: true,
    removePageBorders: true,
    annotationEditorMode: AnnotationEditorType.DISABLE,
    annotationMode: AnnotationMode.ENABLE,
    text: 'Off',
    scrollMode: ScrollMode.PAGE,
    spreadMode: SpreadMode.NONE,
} as const;

const messages = Messages.make(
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
        pages: ({ count }: Record<'count', string>) => `of ${count}`,
        search: 'Find in document',
        previousMatch: 'Previous match',
        nextMatch: 'Next match',
        match: ({ current, total }: Record<'current' | 'total', string>) => `Match ${current} of ${total}`,
        matches: { one: (count) => `${count} match`, other: (count) => `${count} matches` },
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
            zoomIn: 'بزرگ‌نمایی',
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
            pages: ({ count }) => `از ${count}`,
            search: 'جست‌وجو در سند',
            previousMatch: 'مورد قبلی',
            nextMatch: 'مورد بعدی',
            match: ({ current, total }) => `مورد ${current} از ${total}`,
            matches: { other: (count) => `${count} مورد` },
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
            pages: ({ count }) => `من ${count}`,
            search: 'البحث في المستند',
            previousMatch: 'التطابق السابق',
            nextMatch: 'التطابق التالي',
            match: ({ current, total }) => `التطابق ${current} من ${total}`,
            matches: {
                zero: () => 'لا توجد تطابقات',
                one: () => 'تطابق واحد',
                two: () => 'تطابقان',
                few: (count) => `${count} تطابقات`,
                many: (count) => `${count} تطابقًا`,
                other: (count) => `${count} تطابق`,
            },
            document: 'المستند',
            locked: 'كلمة المرور مطلوبة',
            unlock: 'أدخل كلمة المرور لفتح هذا المستند.',
            password: 'كلمة المرور',
            rejected: 'كلمة المرور غير صحيحة',
            open: 'فتح',
        },
    },
);

// --- [MODELS] --------------------------------------------------------------------------

const Fit = Schema.Literals(fits);
const Tool = Schema.Literals(Struct.keys(tools));
const Source = Schema.Struct({ url: Schema.String, enableXfa: Schema.optionalKey(Schema.Boolean) });
const Mode = Schema.TaggedUnion({ Preview: {}, Full: { gestures: Schema.optionalKey(Pdfjs.Gestures) } });
const Saved = Schema.TaggedStruct('Saved', { document: Schema.Uint8Array });
const Emitted = Schema.Union([Pdfjs.Event, Saved]);
const Order = Schema.Union([Pdfjs.Action, Schema.TaggedStruct('Save', {})]);
const Secret = Schema.String.pipe(Schema.Redacted);
class Request extends Schema.Opaque<Request>()(Schema.Struct({ seq: Schema.Int, order: Order })) {}
class Finding extends Schema.Opaque<Finding>()(Schema.Struct({ query: Schema.String, matches: Pdfjs.MatchesCount })) {}
const State = Schema.TaggedUnion({
    Opening: {},
    Locked: { failure: Pdfjs.Event.cases.Failed, draft: Secret },
    Unlocking: { failure: Pdfjs.Event.cases.Failed },
    Showing: { pageLabels: Pdfjs.Event.cases.Ready.fields.pageLabels, snapshot: Pdfjs.Snapshot },
});
const Model = Schema.Struct({
    attempt: Schema.Int,
    password: Schema.Option(Secret),
    state: State,
    pageText: Schema.Option(Schema.String),
    pan: Schema.Boolean,
    find: Schema.Option(Finding),
    request: Schema.Option(Request),
});
const Message = UiSchema.TaggedEnum({
    Received: { event: Emitted },
    Ordered: { order: Order },
    Panned: { pan: Schema.Boolean },
    PageTyped: { text: Schema.String },
    PageLeft: {},
    PageCommitted: { page: Schema.Option(Schema.Int) },
    FindToggled: { open: Schema.Boolean },
    QueryEdited: { query: Schema.String },
    FindStepped: { previous: Schema.Boolean },
    PasswordEdited: { draft: Schema.String },
    PasswordSubmitted: {},
    PasswordDismissed: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const collator = Function.memoize((locale: Intl.Locale) => new Intl.Collator(locale, { usage: 'search', sensitivity: 'base' }));

const ordered = (request: Option.Option<Request>, order: typeof Order.Type) => Option.some(Request.make({ seq: Option.match(request, { onNone: () => 1, onSome: ({ seq }) => seq + 1 }), order }));

const order = (value: typeof Order.Type) => Message.Ordered({ order: value });

const asksPassword = Predicate.or(PdfError.fields.reason.guards.PasswordRequired, PdfError.fields.reason.guards.PasswordRejected);

const prompting = Predicate.or(State.guards.Locked, State.guards.Unlocking);

const FindScope = Mount.makeStream('PdfReaderFind', {}, (node: HTMLElement) =>
    Stream.unwrap(
        Effect.acquireRelease(
            Effect.sync(() => {
                const opener = Option.fromNullOr(node.ownerDocument.activeElement);
                Option.match(Option.fromNullOr(node.querySelector('input')), { onNone: Function.constVoid, onSome: (searchbox) => searchbox.focus() });
                return opener;
            }),
            (opener) =>
                Effect.sync(() => {
                    const focused = node.ownerDocument.activeElement;
                    opener.pipe(
                        Option.filter((held): held is HTMLElement => held instanceof HTMLElement && held.isConnected && (focused === null || focused === node.ownerDocument.body || node.contains(focused))),
                        Option.match({ onNone: Function.constVoid, onSome: (held) => held.focus() }),
                    );
                }),
        ).pipe(Effect.as(Dismissal.trackDismissal(node, { reasons: ['escape-key'] }))),
    ),
);

const Viewing = Mount.makeStream('PdfReader', { args: { source: Source, page: Schema.Int, mode: Mode, password: Model.fields.password, request: Model.fields.request } }, (container: HTMLDivElement, { source, page, mode, password, request }, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const handle = yield* Pdfjs.mount(container, {
                ...source,
                initialPage: page,
                initialScale: 'page-fit',
                password: password.pipe(Option.map(Redacted.value), Option.getOrUndefined),
                ...Mode.match(mode, { Preview: () => preview, Full: ({ gestures }) => ({ gestures }) }),
            });
            const outcomes = yield* Effect.acquireRelease(Queue.unbounded<typeof Emitted.Type>(), Queue.shutdown);
            const seen = Option.match(request, { onNone: () => 0, onSome: ({ seq }) => seq });
            yield* changes.pipe(
                Stream.filterMap(Filter.fromPredicateOption((args: { readonly request: Option.Option<Request> }) => Option.filter(args.request, ({ seq }) => seq > seen))),
                Stream.changesWith((left, right) => left.seq === right.seq),
                Stream.runForEach(({ order: next }) =>
                    Match.value(next).pipe(
                        Match.tag('Save', () =>
                            handle.save.pipe(
                                Effect.tap((document) => Effect.sync(() => new DownloadManager().download(document, source.url, getPdfFilenameFromUrl(source.url)))),
                                Effect.map((document) => Saved.make({ document })),
                                Effect.catchTag('PdfError', ({ reason, message }) => Effect.succeed(Pdfjs.Event.cases.Failed.make({ reason, message }))),
                                Effect.flatMap((outcome) => Queue.offer(outcomes, outcome)),
                            ),
                        ),
                        Match.orElse(handle.dispatch),
                    ),
                ),
                Effect.forkScoped,
            );
            return Stream.merge(handle.events, Stream.fromQueue(outcomes));
        }).pipe(Effect.catchTag('PdfError', ({ reason, message }) => Effect.succeed(Stream.make(Pdfjs.Event.cases.Failed.make({ reason, message }))))),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Reader = Object.assign(
    Html.component({
        name: 'PdfReader',
        props: Schema.Struct({ source: Source, page: Schema.Int, mode: Mode }),
        model: Model,
        message: Message,
        events: Emitted,
        slots: ['actions'],
        reads: { locale: { provider: Messages.Locale, optional: true } },
    }).make({
        init: () => ({ attempt: 0, password: Option.none(), state: State.cases.Opening.make({}), pageText: Option.none(), pan: false, find: Option.none(), request: Option.none() }),
        update: {
            Received: ($, { event }) =>
                Match.valueTags(event, {
                    Ready: ({ pageLabels, snapshot }) => $.evolve({ state: State.cases.Showing.make({ pageLabels, snapshot }) }).emit(event),
                    ViewChanged: ({ snapshot }) => $.evolve({ state: (state) => (State.guards.Showing(state) ? State.cases.Showing.make({ pageLabels: state.pageLabels, snapshot }) : state) }).emit(event),
                    FindUpdated: ({ matchesCount }) => $.evolve({ find: Option.map((finding) => Finding.make({ query: finding.query, matches: matchesCount })) }).emit(event),
                    PageRendered: () => $.emit(event),
                    Saved: () => $.emit(event),
                    Failed: (failure) => (Mode.guards.Full($.props.mode) && asksPassword(failure.reason) ? $.evolve({ state: State.cases.Locked.make({ failure, draft: Redacted.make('') }) }) : $.evolve({ state: State.cases.Opening.make({}) }).emit(event)),
                }),
            Ordered: ($, { order: next }) => $.evolve({ pageText: Option.none(), request: ordered($.model.request, next) }),
            Panned: ($, { pan }) => $.evolve({ pan, request: ordered($.model.request, Pdfjs.Action.cases.SetPan.make({ pan })) }),
            PageTyped: ($, { text }) => $.evolve({ pageText: Option.some(text) }),
            PageLeft: ($) => $.evolve({ pageText: Option.none() }),
            PageCommitted: ($, { page }) =>
                $.evolve({
                    pageText: Option.none(),
                    request: Option.match(page, { onNone: () => $.model.request, onSome: (target) => ordered($.model.request, Pdfjs.Action.cases.GoToPage.make({ page: target })) }),
                }),
            FindToggled: ($, { open }) => (open ? $.evolve({ find: (find) => Option.orElse(find, () => Option.some(Finding.make({ query: '', matches: Pdfjs.MatchesCount.make({ current: 0, total: 0 }) }))) }) : $.evolve({ find: Option.none(), request: ordered($.model.request, Pdfjs.Action.cases.CloseFind.make({})) })),
            QueryEdited: ($, { query }) =>
                $.evolve({
                    find: Option.map((finding) => Finding.make({ query, matches: finding.matches })),
                    request: ordered($.model.request, Pdfjs.Action.cases.Find.make({ query, kind: 'Find' })),
                }),
            FindStepped: ($, { previous }) =>
                Option.match($.model.find, {
                    onNone: () => $.model,
                    onSome: ({ query }) => $.evolve({ request: ordered($.model.request, Pdfjs.Action.cases.Find.make({ query, kind: 'Again', previous })) }),
                }),
            PasswordEdited: ($, { draft }) => $.evolve({ state: (state) => (State.guards.Locked(state) ? State.cases.Locked.make({ failure: state.failure, draft: Redacted.make(draft) }) : state) }),
            PasswordSubmitted: ($) => State.matchOrElse($.model.state, { Locked: ({ failure, draft }) => $.evolve({ attempt: $.model.attempt + 1, password: Option.some(draft), state: State.cases.Unlocking.make({ failure }) }) }, () => $.model),
            PasswordDismissed: ($) => (prompting($.model.state) ? $.evolve({ state: State.cases.Opening.make({}) }).emit($.model.state.failure) : $.model),
        },
        subscriptions: ($) => [Mode.guards.Full($.props.mode) && State.guards.Showing($.model.state) && HtmlSubscription.shortcuts([{ key: 'f', mod: true, whileTyping: true, whileModal: true, message: Message.FindToggled({ open: true }) }])],
        view: (h, model) => {
            const { source, page, mode } = h.props;
            const locale = h.reads.locale ?? undetermined;
            const text = messages(locale);
            const full = Mode.guards.Full(mode);
            const locked = State.matchOrElse(model.state, { Locked: ({ failure, draft }) => Option.some({ rejected: PdfError.fields.reason.guards.PasswordRejected(failure.reason), draft: Redacted.value(draft) }), Unlocking: () => Option.some({ rejected: false, draft: '' }) }, () => Option.none());
            return h.div.attrs({ 'data-pdf-reader': '', 'data-mode': mode._tag, inert: full ? undefined : '' }).children(
                full
                    ? [
                          h.div.attr('data-pdf-reader-header', '').children(
                              State.matchOrElse(
                                  model.state,
                                  {
                                      Showing: ({ pageLabels, snapshot }) => {
                                          const count = pageLabels.length;
                                          const current = snapshot.currentPageNumber;
                                          const shown = Option.getOrElse(Array.get(pageLabels, current - 1), () => `${current}`);
                                          const typed = Option.getOrElse(model.pageText, () => shown);
                                          const go = (target: number) => order(Pdfjs.Action.cases.GoToPage.make({ page: Number.clamp(target, { minimum: 1, maximum: count }) }));
                                          const editing = snapshot.annotationEditorMode !== 'Disabled';
                                          return Toolbar(h, {
                                              key: 'toolbar',
                                              props: { items: ['zoom-out', ...fits, 'zoom-in', 'rotate', 'pan', ...(editing ? Struct.keys(tools) : []), 'find', 'download', 'page'].map((value) => ({ value })) },
                                              view: (toolbar) => {
                                                  const pressing = ({ value, name, icon, action }: { readonly value: string; readonly name: string; readonly icon: IconNode; readonly action: typeof Order.Type }) =>
                                                      Button(h, { element: toolbar.button({ element: h.button.key(value), value }), onPress: order(action) })
                                                          .attrs({ 'aria-label': name, title: name })
                                                          .children(Icon(h, { key: value, props: { icon } }));
                                                  return toolbar
                                                      .root(h.div)
                                                      .attrs({ 'aria-label': text.tools, 'data-pdf-reader-toolbar': '' })
                                                      .children(
                                                          pressing({ value: 'zoom-out', name: text.zoomOut, icon: Minus, action: Pdfjs.Action.cases.StepScale.make({ delta: -1 }) }),
                                                          ToggleGroup(h, {
                                                              key: 'fit',
                                                              props: { value: fits.filter((fit) => fit === snapshot.currentScaleValue), items: fits.map((value) => ({ value })) },
                                                              onEmit: ({ value }) =>
                                                                  Array.head(value).pipe(
                                                                      Option.filter(Schema.is(Fit)),
                                                                      Option.map((fit) => order(Pdfjs.Action.cases.SetScale.make({ value: fit }))),
                                                                      Option.getOrUndefined,
                                                                  ),
                                                              view: (group) => group.root(h.div.attr('aria-label', text.fit)).children(fits.map((fit) => toolbar.button({ element: group.item({ element: h.button.key(fit), value: fit }), value: fit }).children(text[fit]))),
                                                          }),
                                                          pressing({ value: 'zoom-in', name: text.zoomIn, icon: Plus, action: Pdfjs.Action.cases.StepScale.make({ delta: 1 }) }),
                                                          pressing({ value: 'rotate', name: text.rotate, icon: RotateCw, action: Pdfjs.Action.cases.Rotate.make({}) }),
                                                          Toggle(h, { element: toolbar.button({ element: h.button.key('pan'), value: 'pan' }), props: { pressed: model.pan }, onToggle: ({ pressed }) => Message.Panned({ pan: pressed }) })
                                                              .attrs({ 'aria-label': text.pan, title: text.pan })
                                                              .children(Icon(h, { key: 'pan', props: { icon: Hand } })),
                                                          editing
                                                              ? ToggleGroup(h, {
                                                                    key: 'annotate',
                                                                    props: { value: Struct.keys(tools).filter((tool) => tool === snapshot.annotationEditorMode), items: Struct.keys(tools).map((value) => ({ value })) },
                                                                    onEmit: ({ value }) =>
                                                                        order(
                                                                            Pdfjs.Action.cases.Edit.make({
                                                                                editor: Array.head(value).pipe(
                                                                                    Option.filter(Schema.is(Tool)),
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
                                                                                    .children(Icon(h, { key: tool, props: { icon: tools[tool] } })),
                                                                            ),
                                                                        ),
                                                                })
                                                              : undefined,
                                                          Toggle(h, { element: toolbar.button({ element: h.button.key('find'), value: 'find' }), props: { pressed: Option.isSome(model.find) }, onToggle: ({ pressed }) => Message.FindToggled({ open: pressed }) })
                                                              .attrs({ 'aria-label': text.find, title: text.find, 'aria-keyshortcuts': 'Control+F Meta+F' })
                                                              .children(Icon(h, { key: 'find', props: { icon: Search } })),
                                                          pressing({ value: 'download', name: text.download, icon: Download, action: { _tag: 'Save' } }),
                                                          h.label.attr('data-pdf-reader-page', '').children(
                                                              h.span(text.page),
                                                              Input(h, {
                                                                  element: toolbar.input({
                                                                      element: h.input.key('page').attrs({
                                                                          role: 'spinbutton',
                                                                          'aria-valuenow': `${current}`,
                                                                          'aria-valuemin': '1',
                                                                          'aria-valuemax': `${count}`,
                                                                          'aria-valuetext': shown,
                                                                          size: `${Array.max(Array.map(pageLabels, String.length), Number.Order)}`,
                                                                          autocomplete: 'off',
                                                                          enterkeyhint: 'go',
                                                                      }),
                                                                      value: 'page',
                                                                  }),
                                                                  props: { value: typed },
                                                                  onUpdate: ({ value }) => Message.PageTyped({ text: value }),
                                                              })
                                                                  .on('blur', Message.PageLeft())
                                                                  .on(
                                                                      'keydown',
                                                                      HtmlKeyboard.shortcuts([
                                                                          ...Record.collect(steps, (key, delta) => ({ key, whileTyping: true, message: go(current + delta) })),
                                                                          { key: 'Home', whileTyping: true, message: go(1) },
                                                                          { key: 'End', whileTyping: true, message: go(count) },
                                                                          {
                                                                              key: 'Enter',
                                                                              whileTyping: true,
                                                                              message: Message.PageCommitted({
                                                                                  page: Option.map(
                                                                                      Array.findFirstIndex(pageLabels, (candidate) => collator(locale).compare(candidate, typed) === 0),
                                                                                      Number.increment,
                                                                                  ),
                                                                              }),
                                                                          },
                                                                      ]),
                                                                      { preventDefault: true },
                                                                  ),
                                                              h.span(text.pages({ count })),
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
                          model.find.pipe(
                              Option.map((finding) =>
                                  h.search
                                      .key('find')
                                      .attrs({ 'data-pdf-reader-find': '' })
                                      .onMount(FindScope().pipe(Mount.map(() => Message.FindToggled({ open: false }))))
                                      .children(
                                          h.div
                                              .attr('data-pdf-reader-query', '')
                                              .on(
                                                  'keydown',
                                                  HtmlKeyboard.shortcuts([
                                                      { key: 'Enter', shift: true, whileTyping: true, message: Message.FindStepped({ previous: true }) },
                                                      { key: 'Enter', whileTyping: true, message: Message.FindStepped({ previous: false }) },
                                                  ]),
                                                  { preventDefault: true },
                                              )
                                              .children(Field(h, { key: 'query', props: { label: text.search, type: 'search', value: finding.query }, onEmit: { Edited: ({ value }) => Message.QueryEdited({ query: value }), Left: () => undefined } })),
                                          [
                                              { key: 'previous', name: text.previousMatch, icon: ChevronUp, previous: true },
                                              { key: 'next', name: text.nextMatch, icon: ChevronDown, previous: false },
                                          ].map(({ key, name, icon, previous }) =>
                                              Button(h, { element: h.button.key(key), props: { disabled: finding.matches.total === 0 }, onPress: Message.FindStepped({ previous }) })
                                                  .attrs({ 'aria-label': name, title: name })
                                                  .children(Icon(h, { key, props: { icon } })),
                                          ),
                                          h.p.attrs({ role: 'status', 'data-pdf-reader-matches': '' }).children(
                                              Match.value(finding).pipe(
                                                  Match.when({ query: String.isEmpty }, () => undefined),
                                                  Match.when({ matches: { current: Number.isGreaterThan(0) } }, ({ matches }) => text.match(matches)),
                                                  Match.orElse(({ matches }) => text.matches(matches.total)),
                                              ),
                                          ),
                                      ),
                              ),
                              Option.getOrUndefined,
                          ),
                      ]
                    : undefined,
                h.div.attr('data-pdf-reader-frame', '').children(
                    h.div
                        .key(`stage-${model.attempt}`)
                        .attrs({ 'data-pdf-reader-stage': '', 'data-pan': model.pan ? '' : undefined, role: full ? 'region' : undefined, 'aria-label': full ? text.document : undefined, tabindex: full ? '0' : undefined })
                        .on('dblclick', () => (model.pan ? order(Pdfjs.Action.cases.StepScale.make({ delta: 1 })) : undefined))
                        .onMount(Viewing({ source, page, mode, password: model.password, request: model.request }).pipe(Mount.map((event) => Message.Received({ event }))))
                        .children(h.div.class('pdfViewer')),
                ),
                full
                    ? Dialog(h, {
                          key: 'password',
                          props: { open: Option.isSome(locked), title: text.locked, description: text.unlock },
                          onEmit: { RequestedClose: () => Message.PasswordDismissed(), Settled: () => undefined },
                          slots: {
                              body: h.form.on('submit', Message.PasswordSubmitted(), { preventDefault: true }).children(
                                  Field(h, {
                                      key: 'password',
                                      props: { label: text.password, type: 'password', required: true, value: Option.match(locked, { onNone: () => '', onSome: ({ draft }) => draft }), errors: Option.exists(locked, ({ rejected }) => rejected) ? [text.rejected] : [] },
                                      onEmit: { Edited: ({ value }) => Message.PasswordEdited({ draft: value }), Left: () => undefined },
                                  }),
                                  h.div.attr('data-overlay-actions', '').children(h.button.attrs({ type: 'submit', 'data-overlay-accept': '' }).children(text.open)),
                              ),
                          },
                      })
                    : undefined,
            );
        },
    }),
    { Mode, Source, Saved, Emitted },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reader };
