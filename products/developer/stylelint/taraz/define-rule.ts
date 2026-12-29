import type { Lexer } from 'css-tree';
import { Array, Option, Predicate, type Record, Result, Schema, Struct } from 'effect';
import type { Node, Root } from 'postcss';
import stylelint, { type Plugin, type PostcssResult, type Problem, type ProblemLocation, type RuleMessages } from 'stylelint';
import { Stylesheet } from '#/ast/stylesheet';
import { manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const HOST_OPTIONS = ['severity', 'message', 'url', 'reportDisables', 'disableFix'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Site = Pick<Problem, 'node'> & ProblemLocation & { readonly fix?: Problem['fix'] };
type Finding = Site & Pick<Problem, 'message' | 'messageArgs'>;

type Fields = Record.ReadonlyRecord<string, Schema.Decoder<unknown>>;
type Rule<M extends RuleMessages, P extends Schema.Decoder<unknown>, F extends Fields = Record<never, never>> = {
    readonly fixable?: true;
    readonly messages: M;
    readonly primary?: P;
    readonly options: F;
    readonly check: (scope: {
        readonly report: <K extends keyof M>(message: K, site: Node | Site, ...args: M[K] extends (...args: infer A extends NonNullable<Problem['messageArgs']>) => string ? A : []) => Finding;
        readonly result: PostcssResult;
        readonly sheet: Stylesheet;
        readonly sheets: readonly Stylesheet[];
        readonly lexer: Lexer;
        readonly options: Schema.Struct.Type<F>;
        readonly primary: P['Type'] | true;
    }) => Iterable<Finding>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

function defineRule<const M extends RuleMessages, F extends Fields, P extends Schema.Decoder<unknown> = Schema.Never>(name: string, spec: Rule<M, P, F>): Extract<Plugin, { ruleName: string }>;
function defineRule<const M extends RuleMessages, P extends Schema.Decoder<unknown> = Schema.Never>(name: string, spec: Omit<Rule<M, P>, 'options'>): Extract<Plugin, { ruleName: string }>;
function defineRule<M extends RuleMessages, F extends Fields, P extends Schema.Decoder<unknown>>(name: string, spec: Rule<M, P, F> | Omit<Rule<M, P>, 'options'>) {
    return 'options' in spec ? register(name, spec) : register(name, { ...spec, options: {} });
}

const register = <M extends RuleMessages, F extends Fields, P extends Schema.Decoder<unknown>>(name: string, spec: Rule<M, P, F>): Extract<Plugin, { ruleName: string }> => {
    const ruleName = `${manifest.namespace}/${name}` as const;
    const messages = stylelint.utils.ruleMessages(ruleName, spec.messages);
    const enabled = Schema.Literal(true);
    const decodePrimary = Schema.decodeUnknownResult(spec.primary === undefined ? enabled : Schema.Union([enabled, spec.primary]), { errors: 'all' });
    const decodeOptions = Schema.decodeUnknownResult(Schema.Struct(spec.options), { errors: 'all', onExcessProperty: 'error' });
    return {
        ruleName,
        rule: Object.assign(
            (actual: unknown, secondary: unknown) => {
                const primary: Result.Result<P['Type'] | true, Schema.SchemaError> = decodePrimary(actual);
                const options = decodeOptions(Predicate.isObject(secondary) ? Struct.omit(secondary, HOST_OPTIONS) : (secondary ?? {}));
                const invalidOptions = Array.getFailures([primary, options]).map(({ message }) => ({ actual: message.replaceAll(/\s+/gv, ' '), possible: () => false }));
                return (root: Root, result: PostcssResult) => {
                    const { referenceRoots } = result.stylelint;
                    const isValid = stylelint.utils.validateOptions(result, ruleName, ...invalidOptions);
                    const lexer = Option.liftPredicate(result.stylelint.lexer, (value): value is Lexer => isValid && Predicate.hasProperty(value, 'matchType'));
                    const sheet = Stylesheet.of(root, result.stylelint);
                    Option.toArray(Option.all({ primary: Result.getSuccess(primary), options: Result.getSuccess(options), lexer }))
                        .values()
                        .flatMap((configured) =>
                            spec.check({
                                ...configured,
                                report: (message, site, ...args) => ({ message: messages[message], messageArgs: args, ...('type' in site ? { node: site } : site) }),
                                result,
                                sheet,
                                get sheets() {
                                    return [sheet, ...referenceRoots.filter(({ source }) => source?.input.file === undefined || source.input.file !== root.source?.input.file).map((reference) => Stylesheet.of(reference))];
                                },
                            }),
                        )
                        .forEach(({ fix, ...finding }) => {
                            stylelint.utils.report({ ruleName, result, ...finding, ...(fix && { fix }) });
                        });
                };
            },
            { ruleName, messages, meta: { url: manifest.page(name), ...(spec.fixable === true && { fixable: true }) } },
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineRule };
