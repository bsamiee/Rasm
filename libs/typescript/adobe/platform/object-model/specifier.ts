import { Array, Effect, Match, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ESCAPE = /\\(?:u(?<code>[\dA-Fa-f]{4})|(?<character>[\s\S]))/gv;
const QUOTE = /["\\]/gv;
const RANGE = ' to ';
const STEP = /(?<separator>\/\/?)(?<kind>@?[A-Za-z][\w\-]*)(?:\[(?:(?<index>-?\d+)|@(?<key>[^"=\]]+)=(?:(?<number>-?\d+)|"(?<value>(?:[^"\\]|\\[\s\S])*)"))\])?/gvy;

// --- [TYPES] ---------------------------------------------------------------------------

const Selector = Schema.TaggedUnion({ Index: { index: Schema.Int }, Key: { key: Schema.String.check(Schema.isPattern(/^[^"=\]]+$/v)), value: Schema.Union([Schema.Int, Schema.String]) } });
const Step = Schema.Struct({ separator: Schema.Literals(['/', '//']), kind: Schema.String.check(Schema.isPattern(/^@?[A-Za-z][\w\-]*$/v)), selector: Schema.optionalKey(Selector) });

class Specifier extends Schema.Class<Specifier, { readonly brand: unique symbol }>('Specifier')(
    Schema.Struct({ steps: Schema.Array(Step), end: Step.pipe(Schema.NonEmptyArray, Schema.optionalKey) }).check(Schema.makeFilter(({ steps, end }) => end === undefined || Array.isReadonlyArrayNonEmpty(steps), { expected: 'range specifier with non-empty start steps' })),
) {
    static readonly Selector = Selector;
    static readonly Reference = Schema.Struct({ type: Schema.String, specifier: Schema.String, name: Schema.OptionFromOptionalKey(Schema.String), valid: Schema.Boolean });
    static readonly FromString: Schema.Codec<Specifier, string> = Schema.String.annotate({ description: 'Object specifier, / for application' }).pipe(
        Schema.decodeTo(Specifier, {
            decode: SchemaGetter.transformEffect((text: string, options) =>
                Match.value(text).pipe(
                    Match.when('/', () => Option.some({ steps: [] })),
                    Match.when(Predicate.and(String.startsWith('('), String.endsWith(')')), (range) =>
                        Option.gen(function* () {
                            const start = yield* parseSteps(range.slice(1, -1));
                            const end = yield* parseSteps((yield* Option.liftPredicate(start.rest, String.startsWith(RANGE))).slice(RANGE.length));
                            yield* Option.liftPredicate(end.rest, String.isEmpty);
                            return { steps: start.steps, end: end.steps };
                        }),
                    ),
                    Match.orElse((path) => Option.flatMap(parseSteps(path), ({ steps, rest }) => Option.as(Option.liftPredicate(rest, String.isEmpty), { steps }))),
                    Effect.fromOption,
                    Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'object specifier' }, text, options)),
                ),
            ),
            encode: SchemaGetter.transform((specifier) => format(specifier)),
        }),
    );
    static readonly parse = Schema.decodeEffect(Specifier.FromString);
    static readonly root: Specifier = Specifier.make({ steps: [] });
    static readonly encodeReference = Schema.encodeOption(Specifier.Reference);

    child(kind: string, selector?: number | Record.ReadonlyRecord<string, number | string>): Specifier {
        const stated: Option.Option<typeof Selector.Type> = Predicate.isNumber(selector) ? Option.some(Selector.cases.Index.make({ index: selector })) : Option.map(Array.head(Record.toEntries(selector ?? {})), ([key, value]) => Selector.cases.Key.make({ key, value }));
        return Specifier.make({ steps: [...this.steps, { separator: '/', kind, ...Record.getSomes({ selector: stated }) }] });
    }

    get path(): string {
        return format(this);
    }
    get collection(): Specifier {
        return Array.match(this.steps, { onEmpty: () => this, onNonEmpty: (steps) => Specifier.make({ steps: Array.modifyLastNonEmpty(steps, Struct.omit(['selector'])) }) });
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
    get isCollection(): boolean {
        return this.end === undefined && Option.exists(Array.last(this.steps), ({ kind, selector }) => selector === undefined && !kind.startsWith('@'));
    }
    get isProperty(): boolean {
        return Option.exists(Array.last(this.steps), ({ kind }) => kind.startsWith('@'));
    }
    get name(): Option.Option<string> {
        return Option.flatMap(this.selector, Selector.match({ Index: () => Option.none(), Key: ({ key, value }) => (key === 'name' ? Option.some(`${value}`) : Option.none()) }));
    }
    get idKind(): Option.Option<string> {
        return Array.last(this.steps).pipe(
            Option.filter(({ selector }) => this.end === undefined && Selector.guards.Key(selector) && selector.key === 'id'),
            Option.map(Struct.get('kind')),
        );
    }
    get leaf(): string {
        return Array.map([this.steps, ...Array.fromNullishOr(this.end)], (steps) => Option.match(Array.last(steps), { onNone: () => '/', onSome: formatStep })).join(RANGE);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatSelector = Selector.match({ Index: ({ index }) => `[${index}]`, Key: ({ key, value }) => `[@${key}=${Predicate.isNumber(value) ? value : `"${value.replaceAll(QUOTE, globalThis.String.raw`\$&`)}"`}]` });
const formatStep = ({ kind, selector }: typeof Step.Type): string => (selector === undefined ? kind : `${kind}${formatSelector(selector)}`);
const formatSteps = (steps: readonly (typeof Step.Type)[]): string => (Array.isReadonlyArrayEmpty(steps) ? '/' : Array.map(steps, (step) => `${step.separator}${formatStep(step)}`).join(''));
const format = ({ steps, end }: typeof Specifier.Encoded): string => (end === undefined ? formatSteps(steps) : `(${formatSteps(steps)}${RANGE}${formatSteps(end)})`);
const parseSteps = (text: string) =>
    Option.map(Option.liftPredicate(Array.fromIterable(text.matchAll(STEP)), Array.isReadonlyArrayNonEmpty), (matches) => ({
        steps: Array.map(matches, ({ groups = {} }): typeof Step.Encoded => {
            const { separator, kind = '', index, key, number, value = '' } = groups;
            const keyed =
                key === undefined
                    ? undefined
                    : ({ _tag: 'Key', key, value: number === undefined ? value.replaceAll(ESCAPE, (_match, code: string | undefined, character: string | undefined) => (code === undefined ? (character ?? '') : globalThis.String.fromCodePoint(Number.parseInt(code, 16)))) : Number(number) + 0 } as const);
            const selector = index === undefined ? keyed : ({ _tag: 'Index', index: Number(index) + 0 } as const);
            return { separator: separator === '//' ? '//' : '/', kind, ...(selector !== undefined && { selector }) };
        }),
        rest: text.slice(Array.reduce(matches, 0, (length, [step]) => length + step.length)),
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Specifier };
