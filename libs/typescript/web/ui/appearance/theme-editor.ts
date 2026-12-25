import { translate } from '@rasm/intl/translate';
import { UndoHistory } from '@rasm/web-interaction/undo-history';
import { Array, Effect, Equal, Option, Record, Result, Schema, Stream } from 'effect';
import { Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { ThemeDocument } from '#/appearance/theme-document';
import { decorate } from '#/decorate';
import { LocaleProvider } from '#/localization';
import type { Theme } from '#/theme';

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

const Message = UiSchema.TaggedEnum({ Edited: { path: Schema.Array(Schema.String), value: Schema.optionalKey(Schema.Json) }, Renamed: { name: Schema.String }, ParentSelected: { parent: Schema.String }, EditCommitted: {}, Undone: {}, Redone: {}, Discarded: {}, SaveRequested: {} });

const Events = UiSchema.TaggedEnum({ Submitted: { document: ThemeDocument } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isObject = Schema.is(Schema.JsonObject);

const getRule = (rules: Schema.JsonObject, [key = '', ...rest]: readonly string[]): Option.Option<Schema.Json> => {
    const value = Option.fromUndefinedOr(rules[key]);
    return rest.length === 0
        ? value
        : value.pipe(
              Option.filter(isObject),
              Option.flatMap((nested) => getRule(nested, rest)),
          );
};

const setRule = (rules: Schema.JsonObject, [key = '', ...rest]: readonly string[], value: Schema.Json | undefined): Schema.JsonObject => {
    const current = rules[key];
    const next = rest.length === 0 ? value : setRule(isObject(current) ? current : {}, rest, value);
    return next === undefined || (isObject(next) && Object.keys(next).length === 0) ? Object.fromEntries(Object.entries(rules).filter(([name]) => name !== key)) : { ...rules, [key]: next };
};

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
                        Object.assign(node.ownerDocument, { adoptedStyleSheets: node.ownerDocument.adoptedStyleSheets.filter((adopted) => adopted !== sheet) });
                    }),
            ),
            (sheet) =>
                Stream.concat(Stream.make(initial), changes).pipe(
                    Stream.buffer({ capacity: 1, strategy: 'sliding' }),
                    Stream.tap(({ documents, id, site }) => updateSheet(node, resolveTheme(documents, id, site), sheet)),
                    Stream.drain,
                ),
        ),
    ),
);

const resolveTheme = (documents: readonly ThemeDocument[], id: string, site: Schema.JsonObject) => Option.flatMap(Option.fromUndefinedOr(ThemeDocument.resolveAll(documents, site).get(id)), Result.getSuccess);

// --- [COMPOSITION] ---------------------------------------------------------------------

const ThemeEditor = Html.component({
    name: 'ThemeEditor',
    props: Schema.Struct({ value: ThemeDocument, documents: Schema.Array(ThemeDocument), site: Schema.optionalKey(Schema.JsonObject), fonts: Schema.optionalKey(Schema.Array(Schema.String)) }),
    model: UndoHistory.of(ThemeDocument),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
    slots: ['preview'],
}).make({
    init: ({ props }) => UndoHistory.start(props.value),
    update: {
        Edited: ($, { path, value }) => $.set(UndoHistory.commit($.model, ThemeDocument.make({ ...$.model.present, rules: setRule($.model.present.rules, path, value) }), { step: { kind: path.join('.'), time: 0 } })),
        Renamed: ($, { name }) => $.set(name.trim() === '' ? $.model : UndoHistory.commit($.model, ThemeDocument.make({ ...$.model.present, name }), { step: { kind: 'name', time: 0 } })),
        ParentSelected: ($, { parent }) => {
            const { parent: _, ...document } = $.model.present;
            return $.set(UndoHistory.commit($.model, ThemeDocument.make({ ...document, ...(parent !== '' && { parent }) })));
        },
        EditCommitted: ($) => $.set(UndoHistory.replace($.model, $.model.present)),
        Undone: ($) => $.set(UndoHistory.undo($.model)),
        Redone: ($) => $.set(UndoHistory.redo($.model)),
        Discarded: ($) => $.set(UndoHistory.commit($.model, $.props.value)),
        SaveRequested: ($) => $.set($.model).emit(Events.Submitted({ document: $.model.present })),
    },
    view: (h, { past, present, future }) => {
        const { value, site = {}, fonts: installed = [] } = h.props;
        const text = texts(h.reads.locale);
        const documents = [...h.props.documents.filter(({ id }) => id !== present.id), present];
        const theme = resolveTheme(documents, present.id, site);
        const field = (path: readonly string[], label: string, draw: (id: string) => View.Input<typeof Message.Type>) => {
            const id = h.id('field', path.join('-'));
            return decorate(h.div.key(id), 'stack', { axis: 'inline' }).children(
                h.label.attr('for', id).children(label),
                decorate(h.div, 'inputGroup').children(draw(id)),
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
        const valueOf = (key: 'accent' | 'light' | 'dark' | 'control' | 'popup' | 'surface' | 'body' | 'heading' | 'code') => Option.match(fieldValues, { onNone: () => '', onSome: (values) => `${values[key]}` });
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
                                .value(valueOf(key))
                                .on('input', ({ value: picked }) => Message.Edited({ path, value: picked }))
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
                                .value(valueOf(key))
                                .on('input', ({ value: length }) => Message.Edited({ path, value: Number(length) }))
                                .on('change', Message.EditCommitted()),
                        ),
                    ),
                ),
                group(text.fonts, [
                    ...Record.collect(fonts, (key, path) =>
                        field(path, text[key], (id) =>
                            h.input
                                .attrs({ id, list })
                                .value(valueOf(key))
                                .on('change', ({ value: families }) =>
                                    Message.Edited({
                                        path,
                                        value: families
                                            .split(',')
                                            .map((family) => family.trim())
                                            .filter((family) => family !== ''),
                                    }),
                                ),
                        ),
                    ),
                    h.div.key('installed').children(h.datalist.attr('id', list).children(installed.map((family) => h.option.key(family).attr('value', family)))),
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
