import { Array, Equal, Schema, SchemaTransformation } from 'effect';
import { replacedRange } from '#/text/replaced-range';

// --- [VALUES] --------------------------------------------------------------------------

const placeholder = '\uFFFC';

const link = /(?<!\\)(?<slashes>(?:\\\\)*)\[@(?<label>(?:\\.|[^\[\\\]])*)\]\((?<type>[\w\-]+):(?<value>(?:\\.|[^\(\)\\])*)\)/sv;

// --- [TYPES] ---------------------------------------------------------------------------

const Token = Schema.Struct({
    type: Schema.String.check(Schema.isPattern(/^[\w\-]+$/v)),
    value: Schema.String,
    label: Schema.String,
    description: Schema.optionalKey(Schema.String),
    source: Schema.optionalKey(Schema.String),
    data: Schema.String.check(Schema.isPattern(/^[a-z][\d\-a-z]*$/v)).pipe((key) => Schema.Record(key, Schema.String), Schema.optionalKey),
});

const Span = Schema.Struct({ start: Schema.Natural, end: Schema.Natural });

class TokenText extends Schema.Class<TokenText, { readonly brand: unique symbol }>('TokenText')(Schema.Struct({ text: Schema.String, tokens: Schema.Array(Token) }).check(Schema.makeFilter(({ text, tokens }) => countTokens(text) === tokens.length, { expected: 'one place in the text for each token' }))) {
    static readonly Token = Token;
    static readonly Span = Span;

    static readonly of = (...parts: readonly (string | typeof Token.Type)[]): TokenText => TokenText.make({ text: parts.map((part) => (typeof part === 'string' ? part.replaceAll(placeholder, '').replaceAll(/\r\n?/gv, '\n') : placeholder)).join(''), tokens: parts.filter((part) => typeof part !== 'string') });

    static readonly Markup = Schema.String.pipe(
        Schema.decodeTo(
            Schema.toType(TokenText),
            SchemaTransformation.transform({
                decode: (markup) =>
                    TokenText.of(
                        ...Array.chunksOf(markup.split(link), 5).flatMap(([run, slashes, label, type, value]) => [
                            run.replaceAll(/(?<!\\)\\+(?=\[@)/gv, halveSlashes),
                            ...(slashes === undefined || label === undefined || type === undefined || value === undefined ? [] : [halveSlashes(slashes), { type, value: unescape(value), label: unescape(label) }]),
                        ]),
                    ),
                encode: ({ parts }) => parts.map((part, index) => (typeof part === 'string' ? escapeText(part, index < parts.length - 1) : `[@${part.label.replaceAll(/[\[\\\]]/gv, String.raw`\$&`)}](${part.type}:${part.value.replaceAll(/[\(\)\\]/gv, String.raw`\$&`)})`)).join(''),
            }),
        ),
    );

    get length(): number {
        return this.text.length;
    }

    get parts(): readonly (string | typeof Token.Type)[] {
        return this.text.split(placeholder).flatMap((run, index) => [run, ...Array.fromNullishOr(this.tokens[index])]);
    }

    get label(): string {
        return this.parts.map((part) => (typeof part === 'string' ? part : part.label)).join('');
    }

    slice(start: number, end: number = this.length): TokenText {
        const text = this.text.slice(start, end);
        const before = countTokens(this.text.slice(0, start));
        return TokenText.make({ text, tokens: this.tokens.slice(before, before + countTokens(text)) });
    }

    replace({ start, end }: typeof Span.Type, inserted: TokenText): TokenText {
        return TokenText.of(...[this.slice(0, start), inserted, this.slice(end)].flatMap(({ parts }) => parts));
    }

    map(change: (token: typeof Token.Type) => typeof Token.Type): TokenText {
        return TokenText.make({ text: this.text, tokens: this.tokens.map(change) });
    }

    change(next: TokenText): typeof Span.Type & { readonly inserted: TokenText } {
        const { start, end, until } = replacedRange(this.length, next.length, (offset, shift, length) => Equal.equals(this.slice(offset, offset + length), next.slice(offset + shift, offset + shift + length)));
        return { start, end, inserted: next.slice(start, until) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const countTokens = (text: string): number => text.split(placeholder).length - 1;

const unescape = (text: string): string => text.replaceAll(/\\(?<character>.)/gsv, '$<character>');

const halveSlashes = (slashes: string): string => slashes.slice(Math.ceil(slashes.length / 2));

const escapeText = (run: string, followed: boolean): string => {
    const escaped = run.replaceAll(/(?<!\\)\\*(?=\[@)/gv, '$&$&\\');
    return followed ? escaped.replace(/(?<!\\)\\+$/v, '$&$&') : escaped;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TokenText };
