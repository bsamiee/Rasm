import { Array, Data, Function, Predicate, Record, Result, Schema, SchemaAST, String } from 'effect';
import { find, hastToReact, html } from 'property-information';
import { createElement, type HTMLAttributes, type HtmlHTMLAttributes, type ReactElement } from 'react';
import styleToJS from 'style-to-js';

// --- [TYPES] ---------------------------------------------------------------------------

interface DocumentAttributes {
    readonly lang?: string | undefined;
    readonly dir?: typeof Direction.Type | undefined;
    readonly htmlProps?: Omit<HtmlHTMLAttributes<HTMLHtmlElement>, 'children' | 'dangerouslySetInnerHTML' | 'lang' | 'dir'> | undefined;
    readonly bodyProps?: Omit<HTMLAttributes<HTMLBodyElement>, 'children' | 'dangerouslySetInnerHTML'> | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const EVENT_HANDLER_ATTR = /^on[a-z]/u;
const HTML_OMIT_ATTRS: ReadonlySet<string> = new Set(['lang', 'dir']);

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

    // --- [ATTRIBUTES]

    static readonly #toReactProps = (attributes: Iterable<{ readonly name: string; readonly value: string }>, omit?: ReadonlySet<string>): Record.ReadonlyRecord<string, unknown> =>
        Record.fromEntries(
            Array.filterMap(attributes, ({ name, value }): Result.Result<readonly [string, unknown], void> => {
                const lower = String.toLowerCase(name);
                if (omit?.has(lower) === true || EVENT_HANDLER_ATTR.test(lower)) {
                    return Result.failVoid;
                }
                if (lower === 'style') {
                    return Result.try({ try: () => styleToJS(value, { reactCompat: true }), catch: Function.constVoid }).pipe(
                        Result.filterOrFail(Predicate.not(Record.isEmptyRecord), Function.constVoid),
                        Result.map((parsed) => ['style', parsed] as const),
                    );
                }
                const info = find(html, lower);
                const mapped = info.defined ? (hastToReact[info.property] ?? info.property) : lower;
                const reactKey = lower.startsWith('data-') || lower.startsWith('aria-') ? lower : mapped;
                const propValue = info.boolean || (info.overloadedBoolean && (value === '' || String.toLowerCase(value) === lower)) ? true : value;
                return Result.succeed([reactKey, propValue] as const);
            }),
        );

    static readonly documentAttributes = (htmlAttributes: Iterable<{ readonly name: string; readonly value: string }>, bodyAttributes: Iterable<{ readonly name: string; readonly value: string }> = []) => {
        const htmlEntries = [...htmlAttributes];
        const rawLang = htmlEntries.find(({ name }) => String.toLowerCase(name) === 'lang')?.value;
        const rawDir = htmlEntries.find(({ name }) => String.toLowerCase(name) === 'dir')?.value;
        const normalizedDir = rawDir === undefined ? undefined : String.toLowerCase(rawDir);
        return {
            lang: rawLang !== undefined && String.isNonEmpty(rawLang) ? rawLang : undefined,
            dir: Schema.is(Direction)(normalizedDir) ? normalizedDir : undefined,
            htmlProps: Page.#toReactProps(htmlEntries, HTML_OMIT_ATTRS),
            bodyProps: Page.#toReactProps(bodyAttributes),
        };
    };

    // --- [PROPERTIES]

    #data: Readonly<{ readonly id: string; readonly json: ReturnType<typeof Schema.fromJsonString<S>> }> | undefined = undefined;

    get isVoid(): boolean {
        return SchemaAST.isVoid(this.schema.ast);
    }

    get data() {
        this.#data ??= Object.freeze({ id: `${this.name}-data`, json: Schema.fromJsonString(this.schema) });
        return this.#data;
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { Page };
