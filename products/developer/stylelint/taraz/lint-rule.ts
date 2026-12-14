import { parse } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { Lexer } from 'css-tree';
import { Array, Effect, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue } from 'effect';
import type { Node, Root } from 'postcss';
import stylelint, { type Plugin, type PostcssResult, type Problem, type RuleMessages } from 'stylelint';
import { Sheet } from '#/ast/sheet';
import { manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Decoder = Schema.Top & { readonly DecodingServices: never };
type Arguments = NonNullable<Problem['messageArgs']>;
type Site = Node | (Pick<Problem, 'fix'> & { readonly node: Node; readonly index?: number; readonly endIndex?: number });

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
            readonly check: (scope: {
                readonly found: <K extends keyof M>(message: K, site: Site, ...args: M[K] extends (...args: infer A extends Arguments) => string ? A : []) => { readonly message: keyof M; readonly site: Site; readonly args: Arguments };
                readonly root: Root;
                readonly result: PostcssResult;
                readonly sheet: Sheet;
                readonly references: readonly Sheet[];
                readonly registry: Sheet['registry'];
                readonly lexer: Lexer;
                readonly options: Schema.Struct<F>['Type'];
                readonly primary: P['Type'] | true;
            }) => Iterable<{ readonly message: keyof M; readonly site: Site; readonly args: Arguments }>;
        },
    ): Extract<Plugin, { ruleName: string }> {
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
                (actual: unknown, secondary: unknown) => {
                    const primary: Option.Option<P['Type'] | true> = actual === true ? ENABLED : (decodePrimary?.(actual) ?? Option.none());
                    const options = Option.match(Option.fromNullishOr(secondary), {
                        onNone: () => defaults,
                        onSome: (supplied) => (Predicate.isObject(supplied) && Record.keys(supplied).every((key) => optionNames.has(key)) ? decodeOptions(supplied) : Option.none()),
                    });
                    return (root: Root, result: PostcssResult) => {
                        const { referenceRoots } = result.stylelint;
                        const isValid = stylelint.utils.validateOptions(result, ruleName, { actual, possible: () => Option.isSome(primary) }, { actual: secondary, possible: () => Option.isSome(options), optional: true });
                        Option.all({ primary, options, lexer: Option.liftPredicate(result.stylelint.lexer, (value): value is Lexer => isValid && Predicate.hasProperty(value, 'matchType')) }).pipe(
                            Array.fromOption,
                            Array.flatMap((configured) => [
                                ...spec.check({
                                    ...configured,
                                    found: (message, site, ...args) => ({ message, site, args }),
                                    root,
                                    result,
                                    sheet: Sheet.index(root, result.stylelint),
                                    get references() {
                                        return referenceRoots.filter(({ source }) => source?.input.file === undefined || source.input.file !== root.source?.input.file).map((reference) => Sheet.index(reference));
                                    },
                                    get registry() {
                                        return this.sheet.resolve(referenceRoots);
                                    },
                                }),
                            ]),
                            Array.forEach(({ message, site, args }) => {
                                stylelint.utils.report({ ruleName, result, message: messages[message], messageArgs: [...args], ...('node' in site ? site : { node: site }) });
                            }),
                        );
                    };
                },
                { ruleName, messages, meta: { url: manifest.page(name), ...(spec.fixable === true && { fixable: true }) } },
            ),
        };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { LintRule };
