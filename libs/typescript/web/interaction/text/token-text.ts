import { Array, Equal, Schema, SchemaTransformation } from 'effect';
import { replacedRange } from '#/text/replaced-range';

// --- [VALUES] --------------------------------------------------------------------------

const place = '\uFFFC';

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

class TokenText extends Schema.Class<TokenText, { readonly brand: unique symbol }>('TokenText')(Schema.Struct({ text: Schema.String, tokens: Schema.Array(Token) }).check(Schema.makeFilter(({ text, tokens }) => places(text) === tokens.length, { expected: 'one place in the text for each token' }))) {
    static readonly Token = Token;
    static readonly Span = Span;

    static readonly of = (...parts: readonly (string | typeof Token.Type)[]): TokenText => TokenText.make({ text: parts.map((part) => (typeof part === 'string' ? part.replaceAll(place, '').replaceAll(/\r\n?/gv, '\n') : place)).join(''), tokens: parts.filter((part) => typeof part !== 'string') });

    static readonly Markup = Schema.String.pipe(
        Schema.decodeTo(
            Schema.toType(TokenText),
            SchemaTransformation.transform({
                decode: (markup) =>
                    TokenText.of(
                        ...Array.chunksOf(markup.split(link), 5).flatMap(([run, slashes, label, type, value]) => [
                            run.replaceAll(/(?<!\\)\\+(?=\[@)/gv, halved),
                            ...(slashes === undefined || label === undefined || type === undefined || value === undefined ? [] : [halved(slashes), { type, value: plain(value), label: plain(label) }]),
                        ]),
                    ),
                encode: ({ parts }) => parts.map((part, index) => (typeof part === 'string' ? escaped(part, index < parts.length - 1) : `[@${part.label.replaceAll(/[\[\\\]]/gv, String.raw`\$&`)}](${part.type}:${part.value.replaceAll(/[\(\)\\]/gv, String.raw`\$&`)})`)).join(''),
            }),
        ),
    );

    get length(): number {
        return this.text.length;
    }

    get parts(): readonly (string | typeof Token.Type)[] {
        return this.text.split(place).flatMap((run, index) => [run, ...Array.fromNullishOr(this.tokens[index])]);
    }

    get label(): string {
        return this.parts.map((part) => (typeof part === 'string' ? part : part.label)).join('');
    }

    slice(start: number, end: number = this.length): TokenText {
        const text = this.text.slice(start, end);
        const before = places(this.text.slice(0, start));
        return TokenText.make({ text, tokens: this.tokens.slice(before, before + places(text)) });
    }

    replace({ start, end }: typeof Span.Type, inserted: TokenText): TokenText {
        return TokenText.of(...[this.slice(0, start), inserted, this.slice(end)].flatMap(({ parts }) => parts));
    }

    map(change: (token: typeof Token.Type) => typeof Token.Type): TokenText {
        return TokenText.make({ text: this.text, tokens: this.tokens.map(change) });
    }

    change(next: TokenText): typeof Span.Type & { readonly inserted: TokenText } {
        const { start, end, until } = replacedRange(this.length, next.length, (at, shift, length) => Equal.equals(this.slice(at, at + length), next.slice(at + shift, at + shift + length)));
        return { start, end, inserted: next.slice(start, until) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const places = (text: string): number => text.split(place).length - 1;

const plain = (text: string): string => text.replaceAll(/\\(?<character>.)/gsv, '$<character>');

const halved = (slashes: string): string => slashes.slice(Math.ceil(slashes.length / 2));

const escaped = (run: string, followed: boolean): string => {
    const marked = run.replaceAll(/(?<!\\)\\*(?=\[@)/gv, '$&$&\\');
    return followed ? marked.replace(/(?<!\\)\\+$/v, '$&$&') : marked;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TokenText };
