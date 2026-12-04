import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Option, Predicate, Schema, type SchemaAST, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { type Containment, resolve } from '#/containment.es5';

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

class Specifier extends Schema.Class<Specifier, { readonly brand: unique symbol }>('Specifier')({ steps: Schema.Array(Step), end: Step.pipe(Schema.NonEmptyArray, Schema.optionalKey) }) {
    static readonly Selector = Selector;
    static readonly Reference = Schema.Struct({ type: Schema.String, specifier: Schema.String, name: Schema.OptionFromOptionalKey(Schema.String), valid: Schema.Boolean });
    static readonly FromString: Schema.Codec<Specifier, string> = Schema.String.annotate({ description: 'Object specifier, / for the application' }).pipe(
        Schema.decodeTo(Specifier, {
            decode: SchemaGetter.transformEffect((text: string, options) => parse(text, options)),
            encode: SchemaGetter.transform((specifier) => format(specifier)),
        }),
    );
    static readonly locate = (held: Containment, specifier: Pick<Specifier, 'steps' | 'end'>): Effect.Effect<unknown, Unmatched> => {
        const found = resolve(held, specifier);
        return Option.match(Schema.decodeUnknownOption(Unmatched.stated)(found), { onNone: () => Effect.succeed(found), onSome: Effect.fail });
    };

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
        return Option.flatMap(this.selector, (chosen) => (Selector.guards.Key(chosen) && chosen.key === 'name' ? Option.some(`${chosen.value}`) : Option.none()));
    }
    get leaf(): string {
        return Array.map([this.steps, ...Array.fromNullishOr(this.end)], (steps) => Option.match(Array.last(steps), { onNone: () => '/', onSome: formatStep })).join(RANGE);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unquote = (text: string) => text.replaceAll(ESCAPE, (_match, code: string | undefined, character: string | undefined) => (code === undefined ? (character ?? '') : String.fromCodePoint(Number.parseInt(code, 16))));
const formatSelector = Selector.match({
    Index: ({ index }) => `[${index}]`,
    Key: ({ key, value }) => `[@${key}=${Predicate.isNumber(value) ? value : `"${value.replaceAll(QUOTE, String.raw`\$&`)}"`}]`,
});
const formatStep = ({ kind, selector }: typeof Step.Type): string => `${kind}${selector === undefined ? '' : formatSelector(selector)}`;
const formatSteps = (steps: readonly (typeof Step.Type)[]): string => Array.map(steps, (step) => `${step.separator}${formatStep(step)}`).join('') || '/';
const format = ({ steps, end }: typeof Specifier.Encoded): string => (end === undefined ? formatSteps(steps) : `(${formatSteps(steps)}${RANGE}${formatSteps(end)})`);
const parseSteps = (text: string, from: number) => {
    const matched = Array.unfold(from, (at) => {
        STEP.lastIndex = at;
        const found = STEP.exec(text);
        if (found?.groups === undefined) {
            return Option.none();
        }
        const { separator, kind = '', index, key, number, value = '' } = found.groups;
        const keyed = key === undefined ? undefined : ({ _tag: 'Key', key, value: number === undefined ? unquote(value) : Number(number) } as const);
        const selector = index === undefined ? keyed : ({ _tag: 'Index', index: Number(index) } as const);
        const step: typeof Step.Encoded = { separator: separator === '//' ? '//' : '/', kind, ...(selector === undefined ? {} : { selector }) };
        return Option.some([{ step, next: STEP.lastIndex }, STEP.lastIndex] as const);
    });
    return { steps: Array.map(matched, Struct.get('step')), at: Option.match(Array.last(matched), { onNone: () => from, onSome: Struct.get('next') }) };
};
const parse = (text: string, options: SchemaAST.ParseOptions): Effect.Effect<typeof Specifier.Encoded, SchemaIssue.Issue> => {
    const invalid = () => Effect.fail(new SchemaIssue.InvalidValue({ message: `No object specifier ${text}` }, text, options));
    if (text === '/') {
        return Effect.succeed({ steps: [] });
    }
    const ranged = text.startsWith('(');
    const start = parseSteps(text, ranged ? 1 : 0);
    if (Array.isReadonlyArrayEmpty(start.steps)) {
        return invalid();
    }
    if (!ranged) {
        return start.at === text.length ? Effect.succeed({ steps: start.steps }) : invalid();
    }
    if (!text.startsWith(RANGE, start.at)) {
        return invalid();
    }
    const end = parseSteps(text, start.at + RANGE.length);
    return end.at === text.length - 1 && text.endsWith(')') && Array.isReadonlyArrayNonEmpty(end.steps) ? Effect.succeed({ steps: start.steps, end: end.steps }) : invalid();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Specifier };
