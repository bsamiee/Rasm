import { Array, Data, Effect, Function, Option, Predicate, Record, Result, Schema, SchemaGetter, Struct } from 'effect';
import type { Node, Root } from 'postcss';
import stylelint, { type PostcssResult, type Problem, type Rule, type RuleMessages } from 'stylelint';
import { Sheet } from '#/ast/sheet';
import type { Value } from '#/ast/value';
import { manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Decoder = Schema.Top & { readonly DecodingServices: never };

// --- [CONSTANTS] -----------------------------------------------------------------------

const REGEX_LITERAL = /^\/(?<body>.+)\/(?<flags>[a-z]*)$/u;
const STYLELINT_OPTIONS = ['severity', 'message', 'url', 'reportDisables', 'disableFix'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const ENABLED = Schema.Literal(true);
const Matcher = Schema.declare((input: unknown): input is Predicate.Predicate<string> => Predicate.isFunction(input), { expected: 'string predicate' });

class LintRule<RuleName extends string, Body extends Rule> extends Data.Class<{ readonly ruleName: `${string}/${RuleName}`; readonly rule: Body }> {
    // --- [OPTIONS]

    static readonly Pattern = Schema.Union([Schema.String.check(Schema.makeFilter((text: string) => Option.match(regex(text), { onNone: () => true, onSome: Result.isSuccess }), { expected: 'literal string or valid /pattern/flags regular expression' })), Schema.RegExp]).pipe(
        Schema.decodeTo(Matcher, {
            decode: SchemaGetter.transform((pattern: string | RegExp): Predicate.Predicate<string> =>
                pattern instanceof RegExp
                    ? (text) => pattern.test(text)
                    : Option.match(Option.flatMap(regex(pattern), Result.getSuccess), {
                          onNone: () => (text: string) => text === pattern,
                          onSome: (compiled) => (text: string) => compiled.test(text),
                      }),
            ),
            encode: SchemaGetter.forbidden(() => 'a compiled pattern keeps no source'),
        }),
    );

    static readonly Patterns = Schema.Array(LintRule.Pattern).pipe(
        Schema.decodeTo(Matcher, {
            decode: SchemaGetter.transform((tests: readonly Predicate.Predicate<string>[]) => (text: string) => tests.some((test) => test(text))),
            encode: SchemaGetter.forbidden(() => 'compiled patterns keep no source'),
        }),
        Schema.withDecodingDefaultKey(Effect.succeed([])),
    );

    // --- [CONSTRUCTION]

    static make<const Name extends string, const M extends RuleMessages, F extends Record.ReadonlyRecord<string, Decoder>, C, P extends Decoder = Schema.Never>(spec: {
        readonly name: Name;
        readonly fixable?: true;
        readonly messages: M;
        readonly primary?: P;
        readonly options: F;
        readonly compile: (options: Schema.Struct<F>['Type'], primary: P['Type'] | true) => C;
        readonly check: (scope: { readonly root: Root; readonly result: PostcssResult; readonly sheet: Sheet; readonly resolved: ReturnType<typeof Sheet.resolve>; readonly options: C }) => Iterable<
            {
                readonly [K in keyof M]: {
                    readonly node: Node;
                    readonly message: K;
                    readonly args: M[K] extends (...args: infer A extends NonNullable<Problem['messageArgs']>) => string ? Readonly<A> : readonly [];
                    readonly span?: ReturnType<typeof Value.span>;
                    readonly fix?: () => void;
                };
            }[keyof M]
        >;
    }) {
        const ruleName = `${manifest.namespace}/${spec.name}` as const;
        const messages = stylelint.utils.ruleMessages(ruleName, spec.messages);
        const decodePrimary = Schema.decodeUnknownOption(Schema.Union([ENABLED, ...(spec.primary === undefined ? [] : [spec.primary])]));
        const decodeOptions = Schema.decodeUnknownOption(Schema.Struct(spec.options));
        const names = Record.fromIterableWith([...STYLELINT_OPTIONS, ...Record.keys(spec.options)], (key) => [key, [Function.constTrue]]);
        return new LintRule({
            ruleName,
            rule: Object.assign(
                (primary: unknown, secondary: unknown) => {
                    const decodedPrimary = decodePrimary(primary);
                    const decodedOptions = decodeOptions(secondary ?? {});
                    const compiled = Option.all([decodedPrimary, decodedOptions]).pipe(Option.map(([enabled, options]) => spec.compile(options, enabled)));
                    return (root: Root, result: PostcssResult) =>
                        (stylelint.utils.validateOptions(result, ruleName, { actual: primary, possible: () => Option.isSome(decodedPrimary) }, { actual: secondary, possible: names, optional: true }, { actual: secondary, possible: () => Option.isSome(decodedOptions), optional: true }) ? compiled : Option.none()).pipe(
                            Option.map((options) => spec.check({ root, result, sheet: Sheet.index(root), resolved: Sheet.resolve(root, result.stylelint.referenceRoots), options })),
                            Option.getOrElse(Array.empty),
                            (findings) =>
                                Iterator.from(findings).forEach(({ node, message, args, span, fix }) =>
                                    stylelint.utils.report({
                                        ruleName,
                                        result,
                                        node,
                                        message: messages[message],
                                        messageArgs: [...args],
                                        ...(span !== undefined && { index: span.start, endIndex: span.end }),
                                        ...(fix !== undefined && { fix: { apply: fix, node } }),
                                    }),
                                ),
                        );
                },
                { ruleName, messages, meta: { url: manifest.page(spec.name), ...Struct.pick(spec, ['fixable']) } },
            ),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const regex = (text: string): Option.Option<Result.Result<RegExp, unknown>> => Option.fromNullishOr(REGEX_LITERAL.exec(text)?.groups).pipe(Option.map(({ body = '', flags = '' }) => Result.try(() => new RegExp(body, flags))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { LintRule };
