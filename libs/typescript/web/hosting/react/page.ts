import { Array, Data, Record, Result, Schema, SchemaAST, String } from 'effect';
import { type CSSProperties, createElement, type HTMLAttributes, type HtmlHTMLAttributes, type ReactElement } from 'react';

// --- [TYPES] ---------------------------------------------------------------------------

type HtmlProps = Omit<HtmlHTMLAttributes<HTMLHtmlElement>, 'children' | 'dangerouslySetInnerHTML' | 'lang' | 'dir'>;
type BodyProps = Omit<HTMLAttributes<HTMLBodyElement>, 'children' | 'dangerouslySetInnerHTML'>;
interface DocumentAttributes {
    readonly lang?: string | undefined;
    readonly dir?: typeof Direction.Type | undefined;
    readonly htmlProps?: HtmlProps | undefined;
    readonly bodyProps?: BodyProps | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLOBAL_HTML_PROPS: Record.ReadonlyRecord<string, string> = {
    class: 'className',
    tabindex: 'tabIndex',
    contenteditable: 'contentEditable',
    spellcheck: 'spellCheck',
    autocapitalize: 'autoCapitalize',
    autocorrect: 'autoCorrect',
    autofocus: 'autoFocus',
    accesskey: 'accessKey',
    enterkeyhint: 'enterKeyHint',
    inputmode: 'inputMode',
    itemscope: 'itemScope',
    itemtype: 'itemType',
    itemprop: 'itemProp',
    itemref: 'itemRef',
    itemid: 'itemID',
    'xml:lang': 'xmlLang',
    popovertarget: 'popoverTarget',
    popovertargetaction: 'popoverTargetAction',
};
const BOOLEAN_HTML_ATTRS: ReadonlySet<string> = new Set(['hidden', 'inert', 'itemscope', 'autofocus']);
const EVENT_HANDLER_ATTR = /^on[a-z]/u;

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Schema.Literals(['ltr', 'rtl', 'auto']);

class Page<S extends Schema.Codec<unknown, unknown> = typeof Schema.Void> extends Data.Class<{
    readonly name: string;
    readonly schema: S;
    readonly render: (value: S['Type']) => ReactElement;
    readonly attributes?: ((value: S['Type']) => DocumentAttributes) | undefined;
}> {
    // --- [DESCRIPTORS]

    static readonly Direction = Direction;
    static readonly toReactProps = (attributes: Iterable<{ readonly name: string; readonly value: string }>, omit?: ReadonlySet<string>): Record.ReadonlyRecord<string, unknown> =>
        Record.fromEntries(
            Array.filterMap(attributes, ({ name, value }): Result.Result<readonly [string, unknown], void> => {
                const lower = String.toLowerCase(name);
                if (omit?.has(lower) === true || EVENT_HANDLER_ATTR.test(lower)) {
                    return Result.failVoid;
                }
                if (lower === 'style') {
                    const parsed = parseInlineStyle(value);
                    return Object.keys(parsed).length === 0 ? Result.failVoid : Result.succeed(['style', parsed] as const);
                }
                const reactKey = GLOBAL_HTML_PROPS[lower] ?? name;
                if (BOOLEAN_HTML_ATTRS.has(lower)) {
                    return Result.succeed([reactKey, value === '' || String.toLowerCase(value) === lower || value === 'true'] as const);
                }
                return Result.succeed([reactKey, value] as const);
            }),
        );

    // --- [PROPERTIES]

    #json: ReturnType<typeof Schema.fromJsonString<S>> | undefined = undefined;

    get isVoid(): boolean {
        return SchemaAST.isVoid(this.schema.ast);
    }

    get data() {
        this.#json ??= Schema.fromJsonString(this.schema);
        return Object.freeze({ id: `${this.name}-data`, json: this.#json });
    }

    // --- [RENDERING]

    document(value: S['Type'], json: string | undefined, { lang, dir, htmlProps, bodyProps, head }: DocumentAttributes & { readonly head?: string | undefined }): ReactElement {
        const derived = this.attributes?.(value);
        const resolvedLang = derived?.lang ?? lang;
        const resolvedDir = derived?.dir ?? dir;
        const htmlAttributes: HtmlHTMLAttributes<HTMLHtmlElement> = {
            ...htmlProps,
            ...derived?.htmlProps,
            ...(resolvedLang !== undefined && String.isNonEmpty(resolvedLang) ? { lang: resolvedLang } : {}),
            ...(resolvedDir === undefined ? {} : { dir: resolvedDir }),
        };
        const bodyAttributes: HTMLAttributes<HTMLBodyElement> = { ...bodyProps, ...derived?.bodyProps };
        return createElement('html', htmlAttributes, createElement('head', head === undefined ? null : { dangerouslySetInnerHTML: { __html: head } }), createElement('body', bodyAttributes, this.render(value), json === undefined ? null : createElement('script', { id: this.data.id, type: 'application/json' }, json)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseInlineStyle = (raw: string): CSSProperties => {
    const entries = Array.filterMap(raw.split(';'), (declaration) => {
        const colon = declaration.indexOf(':');
        if (colon <= 0) {
            return Result.failVoid;
        }
        const property = declaration.slice(0, colon).trim();
        const value = declaration.slice(colon + 1).trim();
        if (!String.isNonEmpty(property) || !String.isNonEmpty(value)) {
            return Result.failVoid;
        }
        const key = property.startsWith('--') ? property : property.replaceAll(/-(?<letter>[a-z])/gu, (_, letter: string) => String.toUpperCase(letter));
        return Result.succeed([key, value] as const);
    });
    return Record.fromEntries(entries) as CSSProperties;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Page };
