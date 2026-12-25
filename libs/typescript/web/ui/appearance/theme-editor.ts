import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { UndoHistory } from '@rasm/web-interaction/undo-history';
import { Array, Cause, Effect, Equal, Function, Option, Record, Result, Schema, Stream } from 'effect';
import { Command, Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { ThemeDocument } from '#/appearance/theme-document';
import { decorate } from '#/decorate';
import { LocaleProvider } from '#/localization';
import { Theme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    {
        name: 'Name',
        parent: 'Based on',
        site: 'This site',
        colors: 'Colors',
        accent: 'Accent',
        light: 'Light background',
        dark: 'Dark background',
        corners: 'Corners',
        control: 'Buttons and fields',
        popup: 'Menus',
        surface: 'Cards',
        fonts: 'Fonts',
        body: 'Text',
        heading: 'Headings',
        code: 'Code',
        listFonts: 'List installed fonts',
        fontsRefused: 'The browser did not share the installed fonts. Type the name of a font instead.',
        missing: (families: readonly string[], format: Format) => `Not found on this device: ${format.list(families)}. The next font of the list is shown instead.`,
        reset: ({ field }: { readonly field: string }) => `Reset ${field}`,
        undo: 'Undo',
        redo: 'Redo',
        discard: 'Discard changes',
        save: 'Save theme',
        preview: 'Preview',
        unresolvable: 'This theme cannot be shown. Choose another theme to base it on, or reset its fields.',
    },
    {
        ar: {
            name: 'الاسم',
            parent: 'مبني على',
            site: 'هذا الموقع',
            colors: 'الألوان',
            accent: 'لون التمييز',
            light: 'الخلفية الفاتحة',
            dark: 'الخلفية الداكنة',
            corners: 'الزوايا',
            control: 'الأزرار والحقول',
            popup: 'القوائم',
            surface: 'البطاقات',
            fonts: 'الخطوط',
            body: 'النص',
            heading: 'العناوين',
            code: 'الشفرة',
            listFonts: 'عرض الخطوط المثبتة',
            fontsRefused: 'لم يشارك المتصفح الخطوط المثبتة. اكتب اسم الخط بدلًا من ذلك.',
            missing: (families, format) => `غير موجود على هذا الجهاز: ${format.list(families)}. يظهر الخط التالي في القائمة بدلًا منه.`,
            reset: ({ field }) => `إعادة ضبط ${field}`,
            undo: 'تراجع',
            redo: 'إعادة',
            discard: 'تجاهل التغييرات',
            save: 'حفظ السمة',
            preview: 'معاينة',
            unresolvable: 'لا يمكن عرض هذه السمة. اختر سمة أخرى تُبنى عليها أو أعد ضبط حقولها.',
        },
        fa: {
            name: 'نام',
            parent: 'بر پایهٔ',
            site: 'همین سایت',
            colors: 'رنگ‌ها',
            accent: 'رنگ تأکید',
            light: 'پس‌زمینهٔ روشن',
            dark: 'پس‌زمینهٔ تیره',
            corners: 'گوشه‌ها',
            control: 'دکمه‌ها و فیلدها',
            popup: 'منوها',
            surface: 'کارت‌ها',
            fonts: 'قلم‌ها',
            body: 'متن',
            heading: 'عنوان‌ها',
            code: 'کد',
            listFonts: 'فهرست قلم‌های نصب‌شده',
            fontsRefused: 'مرورگر قلم‌های نصب‌شده را در اختیار نگذاشت. نام قلم را بنویسید.',
            missing: (families, format) => `روی این دستگاه پیدا نشد: ${format.list(families)}. به‌جای آن قلم بعدی فهرست نشان داده می‌شود.`,
            reset: ({ field }) => `بازنشانی ${field}`,
            undo: 'واگرد',
            redo: 'ازنو',
            discard: 'دور ریختن تغییرات',
            save: 'ذخیرهٔ پوسته',
            preview: 'پیش‌نمایش',
            unresolvable: 'این پوسته نمایش‌دادنی نیست. پوستهٔ پایهٔ دیگری برگزینید یا فیلدهایش را بازنشانی کنید.',
        },
    },
);

const colors = { accent: ['color', 'tones', 'accent'], light: ['color', 'canvas', 'light'], dark: ['color', 'canvas', 'dark'] } as const;

const corners = { control: ['radius', 'control'], popup: ['radius', 'popup'], surface: ['radius', 'surface'] } as const;

const fonts = { body: ['fonts', 'body', 'families'], heading: ['fonts', 'heading', 'families'], code: ['fonts', 'code', 'families'] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var queryLocalFonts: (() => Promise<readonly { readonly family: string }[]>) | undefined;
}

const Families = Schema.Array(Schema.String);

const Message = UiSchema.TaggedEnum({
    Edited: { path: Schema.Array(Schema.String), value: Schema.optionalKey(Schema.Json) },
    FamiliesTyped: { field: Schema.String, text: Schema.String },
    Renamed: { name: Schema.String },
    ParentSelected: { parent: Schema.String },
    EditCommitted: {},
    Undone: {},
    Redone: {},
    Discarded: {},
    SaveRequested: {},
    FontsMeasured: { missing: Families, canList: Schema.Boolean },
    FontsRequested: {},
    FontsListed: { families: Families },
    FontsRefused: {},
});

const Events = UiSchema.TaggedEnum({ Submitted: { document: ThemeDocument } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isObject = Schema.is(Schema.JsonObject);

const getRule = (rules: Schema.JsonObject, [key = '', ...rest]: readonly string[]): Option.Option<Schema.Json> => {
    const value = Option.fromUndefinedOr(rules[key]);
    return rest.length === 0
        ? value
        : value.pipe(
              Option.filter(isObject),
              Option.flatMap((nestedRules) => getRule(nestedRules, rest)),
          );
};

const setRule = (rules: Schema.JsonObject, [key = '', ...rest]: readonly string[], value: Schema.Json | undefined): Schema.JsonObject => {
    const current = rules[key];
    const next = rest.length === 0 ? value : setRule(isObject(current) ? current : {}, rest, value);
    return next === undefined || (isObject(next) && Object.keys(next).length === 0) ? Object.fromEntries(Object.entries(rules).filter(([name]) => name !== key)) : { ...rules, [key]: next };
};

const ListFonts = Command.make('ThemeEditor.ListFonts', {}, () =>
    Effect.tryPromise({ try: () => globalThis.queryLocalFonts?.() ?? Promise.resolve([]), catch: () => Message.FontsRefused() }).pipe(Effect.match({ onFailure: Function.identity, onSuccess: (faces) => Message.FontsListed({ families: Array.dedupe(faces.map(({ family }) => family)) }) })),
);

const measureFonts = Effect.fnUntraced(function* ({ ownerDocument }: HTMLElement, theme: Option.Option<Theme>) {
    const families = theme.pipe(
        Option.map(({ fonts: roles }) => Array.dedupe(Record.values(roles).flatMap((stack) => stack.families)).filter((family) => !Theme.genericFamilies.has(family))),
        Option.getOrElse((): readonly string[] => []),
    );
    yield* Effect.forEach(families, (family) => Effect.ignore(Effect.tryPromise({ try: () => ownerDocument.fonts.load(`1em ${CSS.escape(family)}`), catch: (cause) => new Cause.UnknownError(cause) })), { concurrency: 'unbounded', discard: true });
    const canvas = ownerDocument.createElement('canvas').getContext('2d');
    const widthOf = (stack: string) => (canvas === null ? Number.NaN : Object.assign(canvas, { font: `72px ${stack}` }).measureText('mmwwiill 0123 سلام').width);
    const missing = families.filter((family) => ['monospace', 'serif'].every((base) => widthOf(`${CSS.escape(family)}, ${base}`) === widthOf(base)));
    return Message.FontsMeasured({ missing, canList: 'queryLocalFonts' in globalThis });
});

const updateSheet = (node: HTMLElement, theme: Option.Option<Theme>, sheet: CSSStyleSheet) =>
    Effect.sync(() => {
        const css = Option.flatMap(theme, (value) => Result.getSuccess(value.toCss({ selector: `#${CSS.escape(node.id)}`, declarations: 'unregistered' })));
        sheet.replaceSync(Option.getOrElse(css, () => ''));
    });

const Preview = Mount.makeStream('ThemeEditor.Preview', { args: { documents: Schema.Array(ThemeDocument), id: Schema.String, site: Schema.JsonObject } }, (node: HTMLElement, initial, changes) =>
    Stream.unwrap(
        Effect.map(
            Effect.acquireRelease(
                Effect.sync(() => {
                    const sheet = new CSSStyleSheet();
                    node.ownerDocument.adoptedStyleSheets.push(sheet);
                    return sheet;
                }),
                (sheet) =>
                    Effect.sync(() => {
                        Object.assign(node.ownerDocument, { adoptedStyleSheets: node.ownerDocument.adoptedStyleSheets.filter((styleSheet) => styleSheet !== sheet) });
                    }),
            ),
            (sheet) =>
                Stream.concat(Stream.make(initial), changes).pipe(
                    Stream.buffer({ capacity: 1, strategy: 'sliding' }),
                    Stream.map(({ documents, id, site }) => resolveTheme(documents, id, site)),
                    Stream.tap((theme) => updateSheet(node, theme, sheet)),
                    Stream.mapEffect((theme) => measureFonts(node, theme)),
                    Stream.changes,
                ),
        ),
    ),
);

const resolveTheme = (documents: readonly ThemeDocument[], id: string, site: Schema.JsonObject) => Option.flatMap(Option.fromUndefinedOr(ThemeDocument.resolveAll(documents, site).get(id)), Result.getSuccess);

// --- [COMPOSITION] ---------------------------------------------------------------------

const ThemeEditor = Html.component({
    name: 'ThemeEditor',
    props: Schema.Struct({ value: ThemeDocument, documents: Schema.Array(ThemeDocument), site: Schema.optionalKey(Schema.JsonObject), fonts: Schema.optionalKey(Schema.Array(Schema.String)) }),
    model: Schema.Struct({ history: UndoHistory.of(ThemeDocument), typed: Schema.Option(Schema.Struct({ field: Schema.String, text: Schema.String })), missing: Families, suggestedFonts: Families, listing: Schema.Literals(['unavailable', 'offered', 'listed', 'refused']) }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
    slots: ['preview'],
}).make({
    init: ({ props }) => ({ history: UndoHistory.start(props.value), typed: Option.none(), missing: [], suggestedFonts: [], listing: 'unavailable' }),
    update: {
        Edited: ($, { path, value }) => $.evolve({ typed: Option.none(), history: (history) => UndoHistory.commit(history, ThemeDocument.make({ ...history.present, rules: setRule(history.present.rules, path, value) }), { step: { kind: path.join('.'), time: 0 } }) }),
        FamiliesTyped: ($, { field, text }) => $.evolve({ typed: Option.some({ field, text }) }),
        Renamed: ($, { name }) => (name.trim() === '' ? $.model : $.evolve({ history: (history) => UndoHistory.commit(history, ThemeDocument.make({ ...history.present, name }), { step: { kind: 'name', time: 0 } }) })),
        ParentSelected: ($, { parent }) => {
            const { parent: _, ...document } = $.model.history.present;
            return $.evolve({ history: (history) => UndoHistory.commit(history, ThemeDocument.make({ ...document, ...(parent !== '' && { parent }) })) });
        },
        EditCommitted: ($) => $.evolve({ typed: Option.none(), history: (history) => UndoHistory.replace(history, history.present) }),
        Undone: ($) => $.evolve({ history: (history) => UndoHistory.undo(history) }),
        Redone: ($) => $.evolve({ history: (history) => UndoHistory.redo(history) }),
        Discarded: ($) => $.evolve({ history: (history) => UndoHistory.commit(history, $.props.value) }),
        SaveRequested: ($) => $.set($.model).emit(Events.Submitted({ document: $.model.history.present })),
        FontsMeasured: ($, { missing, canList }) => $.evolve({ missing, listing: (listing) => (canList && listing === 'unavailable' ? 'offered' : listing) }),
        FontsRequested: ($) => $.set($.model).run(ListFonts.make({})),
        FontsListed: ($, { families }) => $.evolve({ suggestedFonts: families, listing: 'listed' }),
        FontsRefused: ($) => $.evolve({ listing: 'refused' }),
    },
    view: (h, { history: { past, present, future }, typed, missing, suggestedFonts, listing }) => {
        const { value, site = {}, fonts: offered = [] } = h.props;
        const text = texts(h.reads.locale);
        const documents = [...h.props.documents.filter(({ id }) => id !== present.id), present];
        const theme = resolveTheme(documents, present.id, site);
        const field = (path: readonly string[], label: string, renderControl: (id: string) => View.Input<typeof Message.Type>) => {
            const id = h.id('field', path.join('-'));
            return decorate(h.div.key(id), 'stack', { axis: 'inline' }).children(
                h.label.attr('for', id).children(label),
                decorate(h.div, 'inputGroup').children(renderControl(id)),
                Option.isNone(getRule(present.rules, path)) ? undefined : decorate(h.button.attrs({ type: 'button', 'aria-label': text.reset({ field: label }) }).on('click', Message.Edited({ path })), 'button', { size: 's', variant: 'ghost', shape: 'square' }).children('↺'),
            );
        };
        const group = <const Rows extends View.Children<typeof Message.Type, never>>(legend: string, rows: Rows) => decorate(h.fieldset.key(legend), 'stack').children(h.legend(legend), rows);
        const fieldValues = Option.map(theme, ({ color, radius, fonts: { body, heading, code } }) => ({
            accent: color.tones.accent.toHex(),
            light: color.canvas.light.toHex(),
            dark: color.canvas.dark.toHex(),
            ...radius,
            body: body.families.join(', '),
            heading: heading.families.join(', '),
            code: code.families.join(', '),
        }));
        const formatValue = (key: 'accent' | 'light' | 'dark' | 'control' | 'popup' | 'surface' | 'body' | 'heading' | 'code') => Option.match(fieldValues, { onNone: () => '', onSome: (values) => `${values[key]}` });
        const list = h.id('fonts');
        return decorate(h.form, 'stack')
            .on('submit', Message.SaveRequested(), { preventDefault: true })
            .children(
                group(text.name, [
                    decorate(h.div.key('name'), 'inputGroup').children(
                        h.input
                            .attrs({ required: '', 'aria-label': text.name })
                            .value(present.name)
                            .on('input', ({ value: name }) => Message.Renamed({ name }))
                            .on('change', Message.EditCommitted()),
                    ),
                    decorate(h.div.key('parent'), 'stack', { axis: 'inline' }).children(
                        h.label.attr('for', h.id('parent')).children(text.parent),
                        h.select
                            .attr('id', h.id('parent'))
                            .value(present.parent ?? '')
                            .on('change', ({ value: parent }) => Message.ParentSelected({ parent }))
                            .children(
                                h.option.key('').attr('value', '').children(text.site),
                                ThemeDocument.parentsFor(documents, present).map(({ id, name }) => h.option.key(id).attr('value', id).children(name)),
                            ),
                    ),
                ]),
                group(
                    text.colors,
                    Record.collect(colors, (key, path) =>
                        field(path, text[key], (id) =>
                            h.input
                                .attrs({ id, type: 'color' })
                                .value(formatValue(key))
                                .on('input', ({ value: color }) => Message.Edited({ path, value: color }))
                                .on('change', Message.EditCommitted()),
                        ),
                    ),
                ),
                group(
                    text.corners,
                    Record.collect(corners, (key, path) =>
                        field(path, text[key], (id) =>
                            h.input
                                .attrs({ id, type: 'range', min: '0', max: '2', step: '0.0625' })
                                .value(formatValue(key))
                                .on('input', ({ value: length }) => Message.Edited({ path, value: Number(length) }))
                                .on('change', Message.EditCommitted()),
                        ),
                    ),
                ),
                group(text.fonts, [
                    ...Record.collect(fonts, (key, path) =>
                        field(path, text[key], (id) =>
                            h.input
                                .attrs({ id, list, ...(missing.length > 0 && { 'aria-describedby': h.id('missing') }) })
                                .value(
                                    typed.pipe(
                                        Option.filter((entry) => entry.field === key),
                                        Option.match({ onNone: () => formatValue(key), onSome: (entry) => entry.text }),
                                    ),
                                )
                                .on('input', ({ value: entered }) => Message.FamiliesTyped({ field: key, text: entered }))
                                .on('blur', Message.EditCommitted())
                                .on('change', ({ value: entered }) => {
                                    const families = entered
                                        .split(',')
                                        .map((family) => family.trim())
                                        .filter((family) => family !== '');
                                    return Message.Edited({ path, ...(families.length > 0 && { value: families }) });
                                }),
                        ),
                    ),
                    h.div.key('installed').children(h.datalist.attr('id', list).children(Array.union(offered, suggestedFonts).map((family) => h.option.key(family).attr('value', family)))),
                    missing.length > 0 ? h.p.key('missing').attr('id', h.id('missing')).children(text.missing(missing)) : undefined,
                    listing === 'offered' ? decorate(h.button.key('list').attr('type', 'button').on('click', Message.FontsRequested()), 'button', { variant: 'ghost' }).children(text.listFonts) : undefined,
                    listing === 'refused' ? h.p.key('refused').attr('role', 'status').children(text.fontsRefused) : undefined,
                ]),
                Option.isNone(theme) ? h.p.attr('role', 'alert').children(text.unresolvable) : undefined,
                h.section
                    .attrs({ id: h.id('preview'), 'aria-label': text.preview })
                    .onMount(Preview({ documents, id: present.id, site }))
                    .children(h.slots.preview),
                decorate(h.div, 'stack', { axis: 'inline' }).children(
                    decorate(h.button.attr('type', 'button').disabled(!Array.isReadonlyArrayNonEmpty(past)).on('click', Message.Undone()), 'button').children(text.undo),
                    decorate(h.button.attr('type', 'button').disabled(!Array.isReadonlyArrayNonEmpty(future)).on('click', Message.Redone()), 'button').children(text.redo),
                    decorate(h.button.attr('type', 'button').disabled(Equal.equals(present, value)).on('click', Message.Discarded()), 'button', { variant: 'ghost' }).children(text.discard),
                    decorate(h.button.attr('type', 'submit').disabled(Option.isNone(theme)), 'button', { variant: 'solid', tone: 'accent' }).children(text.save),
                ),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThemeEditor };
