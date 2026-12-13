import { parse } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Effect, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue } from 'effect';
import type { Node, Root } from 'postcss';
import stylelint, { type PostcssResult, type Problem, type Rule, type RuleMessages } from 'stylelint';
import { Sheet } from '#/ast/sheet';
import type { Value } from '#/ast/value';
import { manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Decoder = Schema.Top & { readonly DecodingServices: never };

// --- [CONSTANTS] -----------------------------------------------------------------------

const REGEX_LITERAL = /^\/(?<body>.*)\/(?<flags>[a-z]*)$/u;
const STYLELINT_OPTIONS = ['severity', 'message', 'url', 'reportDisables', 'disableFix'] as const;
const ENABLED = Option.some(true as const);

// --- [MODELS] --------------------------------------------------------------------------

const Matcher = Schema.declare((input: unknown): input is Predicate.Predicate<string> => Predicate.isFunction(input), { expected: 'string predicate' });

const Pattern = Schema.Union([Schema.String, Schema.RegExp]).pipe(
    Schema.decodeTo(Matcher, {
        decode: SchemaGetter.transformEffect((pattern: string | RegExp, options) => {
            const literal = typeof pattern === 'string' ? REGEX_LITERAL.exec(pattern)?.groups : undefined;
            return literal === undefined && typeof pattern === 'string'
                ? Effect.succeed((text: string) => text === pattern)
                : Effect.try({
                      try: () => {
                          const compiled = new RegExp(literal?.['body'] ?? pattern, literal?.['flags']);
                          return (text: string) => text.search(compiled) !== -1;
                      },
                      catch: () => new SchemaIssue.InvalidValue({ expected: 'literal string or valid /pattern/flags regular expression' }, pattern, options),
                  });
        }),
        encode: SchemaGetter.forbidden(() => 'a compiled pattern keeps no source'),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const LintRule = {
    Pattern,
    Patterns: Schema.Array(Pattern).pipe(
        Schema.decodeTo(Matcher, {
            decode: SchemaGetter.transform((tests: readonly Predicate.Predicate<string>[]) => (text: string) => tests.some((test) => test(text))),
            encode: SchemaGetter.forbidden(() => 'compiled patterns keep no source'),
        }),
        Schema.withDecodingDefaultKey(Effect.succeed([])),
    ),

    make<const M extends RuleMessages, F extends Record.ReadonlyRecord<string, Decoder>, P extends Decoder = Schema.Never>(
        url: string,
        spec: {
            readonly fixable?: true;
            readonly messages: M;
            readonly primary?: P;
            readonly options: F;
            readonly check: (scope: { readonly root: Root; readonly result: PostcssResult; readonly sheet: Sheet; readonly resolved: ReturnType<typeof Sheet.resolve>; readonly options: Schema.Struct<F>['Type']; readonly primary: P['Type'] | true }) => Iterable<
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
        },
    ) {
        const { name } = parse(fileURLToPath(url));
        const ruleName = `${manifest.namespace}/${name}` as const;
        const messages = stylelint.utils.ruleMessages(ruleName, spec.messages);
        const decodePrimary = spec.primary === undefined ? undefined : Schema.decodeUnknownOption(spec.primary);
        const decodeOptions = Schema.decodeUnknownOption(Schema.Struct(spec.options));
        const defaults = decodeOptions({});
        const optionNames = new Set([...STYLELINT_OPTIONS, ...Record.keys(spec.options)]);
        return {
            ruleName,
            rule: Object.assign(
                (primary: unknown, secondary: unknown) => {
                    const decodedPrimary: Option.Option<P['Type'] | true> = primary === true ? ENABLED : (decodePrimary?.(primary) ?? Option.none());
                    const decodedOptions = Option.match(Option.fromNullishOr(secondary), {
                        onNone: () => defaults,
                        onSome: (supplied) => (Predicate.isObject(supplied) && Record.keys(supplied).every((key) => optionNames.has(key)) ? decodeOptions(supplied) : Option.none()),
                    });
                    return (root: Root, result: PostcssResult) =>
                        stylelint.utils.validateOptions(result, ruleName, { actual: primary, possible: () => Option.isSome(decodedPrimary) }, { actual: secondary, possible: () => Option.isSome(decodedOptions), optional: true }) && Option.isSome(decodedPrimary) && Option.isSome(decodedOptions)
                            ? Iterator.from(
                                  spec.check({
                                      root,
                                      result,
                                      sheet: Sheet.index(root),
                                      get resolved() {
                                          return Sheet.resolve(root, result.stylelint.referenceRoots);
                                      },
                                      options: decodedOptions.value,
                                      primary: decodedPrimary.value,
                                  }),
                              ).forEach(({ node, message, args, span, fix }) =>
                                  stylelint.utils.report({
                                      ruleName,
                                      result,
                                      node,
                                      message: messages[message],
                                      messageArgs: [...args],
                                      ...(span !== undefined && { index: span.start, endIndex: span.end }),
                                      ...(fix !== undefined && { fix: { apply: fix, node } }),
                                  }),
                              )
                            : undefined;
                },
                { ruleName, messages, meta: { url: manifest.page(name), ...(spec.fixable === true && { fixable: true }) } },
            ),
        } as const satisfies { readonly ruleName: string; readonly rule: Rule };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { LintRule };
