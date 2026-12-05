import { Data, type Record, Schema } from 'effect';
import { createContext, createElement, type ReactElement } from 'react';

// --- [TYPES] ---------------------------------------------------------------------------

interface DocumentAttributes {
    readonly lang?: string;
    readonly dir?: 'ltr' | 'rtl' | 'auto';
    readonly htmlProps?: Record.ReadonlyRecord<string, string>;
    readonly bodyProps?: Record.ReadonlyRecord<string, string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const Nonce = createContext<string | undefined>(undefined);

// --- [MODELS] --------------------------------------------------------------------------

class Page<S extends Schema.Codec<unknown, unknown> = typeof Schema.Void> extends Data.Class<{
    readonly name: string;
    readonly schema: S;
    readonly render: (value: S['Type']) => ReactElement;
    readonly attributes?: (value: S['Type']) => DocumentAttributes;
}> {
    static readonly Nonce = Nonce;

    readonly #data = { id: `${this.name}-data`, json: Schema.fromJsonString(this.schema) };

    get data() {
        return this.#data;
    }

    document(value: S['Type'], json: string | undefined, { lang, dir, htmlProps, bodyProps, head, nonce }: DocumentAttributes & { readonly head?: string; readonly nonce?: string }): ReactElement {
        const derived = this.attributes?.(value);
        const resolvedLang = derived?.lang ?? lang;
        const resolvedDir = derived?.dir ?? dir;
        const htmlAttributes = {
            ...htmlProps,
            ...derived?.htmlProps,
            ...(resolvedLang === undefined || resolvedLang === '' ? {} : { lang: resolvedLang }),
            ...(resolvedDir === undefined ? {} : { dir: resolvedDir }),
        };
        const bodyAttributes = { ...bodyProps, ...derived?.bodyProps };
        const content = createElement(
            'html',
            htmlAttributes,
            createElement('head', head === undefined ? null : { dangerouslySetInnerHTML: { __html: head } }),
            createElement('body', bodyAttributes, this.render(value), json === undefined ? null : createElement('script', { id: this.data.id, type: 'application/json' }, json)),
        );
        return nonce === undefined ? content : createElement(Nonce, { value: nonce }, content);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Page };
