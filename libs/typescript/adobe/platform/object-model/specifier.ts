import { Array, Effect, Option, Predicate, Schema, type SchemaAST, SchemaGetter, SchemaIssue, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RANGE = ' to ';
const QUOTE = /["\\]/gu;
const ESCAPE = /\\(?:u(?<code>[\dA-Fa-f]{4})|(?<character>[\s\S]))/gu;
const STEP = /(?<separator>\/\/?)(?<kind>@?[A-Za-z][\w-]*)(?:\[(?:(?<index>-?\d+)|@(?<key>[^="\]]+)=(?:(?<number>-?\d+)|"(?<value>(?:[^"\\]|\\[\s\S])*(?:"[^"\]]*"(?:[^"\\]|\\[\s\S])*)*)"))\])?/uy;

// --- [MODELS] --------------------------------------------------------------------------

const Selector = Schema.TaggedUnion({
    Index: { index: Schema.Int },
    Key: { key: Schema.String, value: Schema.Union([Schema.Int, Schema.String]) },
});
const Step = Schema.Struct({ separator: Schema.Literals(['/', '//']), kind: Schema.String, selector: Schema.optionalKey(Selector) });

class Specifier extends Schema.Class<Specifier, { readonly brand: unique symbol }>('Specifier')(
    Schema.Struct({ steps: Schema.Array(Step), end: Step.pipe(Schema.NonEmptyArray, Schema.optionalKey) }).check(
        Schema.makeFilter(({ steps, end }) => end === undefined || Array.isReadonlyArrayNonEmpty(steps), {
            expected: 'range specifier with non-empty start steps',
        }),
    ),
) {
    static readonly Selector = Selector;
    static readonly Reference = Schema.Struct({ type: Schema.String, specifier: Schema.String, name: Schema.OptionFromOptionalKey(Schema.String), valid: Schema.Boolean });
    static readonly FromString: Schema.Codec<Specifier, string> = Schema.String.annotate({ description: 'Object specifier, / for application' }).pipe(
        Schema.decodeTo(Specifier, {
            decode: SchemaGetter.transformEffect((text: string, options) => parse(text, options)),
            encode: SchemaGetter.transform((specifier) => format(specifier)),
        }),
    );

    get path(): string {
        return format(this);
    }
    get root(): boolean {
        return Array.isReadonlyArrayEmpty(this.steps);
    }
    get selector() {
        return Option.flatMapNullishOr(Array.last(this.steps), Struct.get('selector'));
    }
    get parent(): string {
        return formatSteps(Array.dropRight(this.steps, 1));
    }
    get withoutSelector(): string {
        return formatSteps(Array.isReadonlyArrayNonEmpty(this.steps) ? Array.modifyLastNonEmpty(this.steps, Struct.omit(['selector'])) : this.steps);
    }
    get isProperty(): boolean {
        return Option.exists(Array.last(this.steps), ({ kind }) => kind.startsWith('@'));
    }
    get name(): Option.Option<string> {
        return Option.flatMap(this.selector, Selector.match({ Index: () => Option.none(), Key: ({ key, value }) => (key === 'name' ? Option.some(`${value}`) : Option.none()) }));
    }
    get leaf(): string {
        return Array.map([this.steps, ...Array.fromNullishOr(this.end)], (steps) => Option.match(Array.last(steps), { onNone: () => '/', onSome: formatStep })).join(RANGE);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatSelector = Selector.match({
    Index: ({ index }) => `[${index}]`,
    Key: ({ key, value }) => `[@${key}=${Predicate.isNumber(value) ? value : `"${value.replaceAll(QUOTE, String.raw`\$&`)}"`}]`,
});
const formatStep = ({ kind, selector }: typeof Step.Type): string => (selector === undefined ? kind : `${kind}${formatSelector(selector)}`);
const formatSteps = (steps: readonly (typeof Step.Type)[]): string => (Array.isReadonlyArrayEmpty(steps) ? '/' : Array.map(steps, (step) => `${step.separator}${formatStep(step)}`).join(''));
const format = ({ steps, end }: typeof Specifier.Encoded): string => (end === undefined ? formatSteps(steps) : `(${formatSteps(steps)}${RANGE}${formatSteps(end)})`);
const parseSteps = (text: string, from: number) => {
    const matched = Array.unfold(from, (offset) => {
        STEP.lastIndex = offset;
        const match = STEP.exec(text);
        if (match?.groups === undefined) {
            return Option.none();
        }
        const { separator, kind = '', index, key, number, value = '' } = match.groups;
        const keyed =
            key === undefined
                ? undefined
                : ({
                      _tag: 'Key',
                      key,
                      value: number === undefined ? value.replaceAll(ESCAPE, (_match, code: string | undefined, character: string | undefined) => (code === undefined ? (character ?? '') : String.fromCodePoint(Number.parseInt(code, 16)))) : Number(number),
                  } as const);
        const selector = index === undefined ? keyed : ({ _tag: 'Index', index: Number(index) } as const);
        const step: typeof Step.Encoded = { separator: separator === '//' ? '//' : '/', kind, ...(selector === undefined ? {} : { selector }) };
        return Option.some([{ step, next: STEP.lastIndex }, STEP.lastIndex] as const);
    });
    return { steps: Array.map(matched, Struct.get('step')), offset: Option.match(Array.last(matched), { onNone: () => from, onSome: Struct.get('next') }) };
};
const parse = (text: string, options: SchemaAST.ParseOptions): Effect.Effect<typeof Specifier.Encoded, SchemaIssue.Issue> => {
    const invalid = () => Effect.fail(new SchemaIssue.InvalidValue({ message: `Invalid object specifier: ${text}` }, text, options));
    if (text === '/') {
        return Effect.succeed({ steps: [] });
    }
    const isRange = text.startsWith('(');
    if (isRange && !text.endsWith(')')) {
        return invalid();
    }
    const start = parseSteps(text, isRange ? 1 : 0);
    if (Array.isReadonlyArrayEmpty(start.steps)) {
        return invalid();
    }
    if (!isRange) {
        return start.offset === text.length ? Effect.succeed({ steps: start.steps }) : invalid();
    }
    if (!text.startsWith(RANGE, start.offset)) {
        return invalid();
    }
    const end = parseSteps(text, start.offset + RANGE.length);
    return end.offset === text.length - 1 && Array.isReadonlyArrayNonEmpty(end.steps) ? Effect.succeed({ steps: start.steps, end: end.steps }) : invalid();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Specifier };
