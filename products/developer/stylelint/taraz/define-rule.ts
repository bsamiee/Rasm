import type { Lexer } from 'css-tree';
import { Array, Predicate, type Record, Result, Schema, Struct } from 'effect';
import type { Node, Root } from 'postcss';
import stylelint, { type Plugin, type PostcssResult, type Problem, type ProblemLocation, type RuleMessages } from 'stylelint';
import { Stylesheet } from '#/ast/stylesheet';
import { manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const HOST_OPTIONS = ['severity', 'message', 'url', 'reportDisables', 'disableFix'] as const;
const readLexer = Schema.decodeUnknownSync(Schema.declare((value: unknown): value is Lexer => Predicate.hasProperty(value, 'matchType')));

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
    const rule = (actual: unknown, secondary: unknown) => {
        const primary: Result.Result<P['Type'] | true, Schema.SchemaError> = decodePrimary(actual);
        const options = decodeOptions(Predicate.isObject(secondary) ? Struct.omit(secondary, HOST_OPTIONS) : (secondary ?? {}));
        const settings = Result.all({ primary, options });
        return (root: Root, result: PostcssResult) =>
            Result.match(settings, {
                onFailure: () => {
                    const errors = Array.getFailures([primary, options]).map(({ message }) => ({ actual: message.replaceAll(/\s+/gv, ' '), possible: () => false }));
                    stylelint.utils.validateOptions(result, ruleName, ...errors);
                },
                onSuccess: (configured) => {
                    const lexer = readLexer(result.stylelint.lexer);
                    const sheet = Stylesheet.of(root, lexer, result.stylelint);
                    const findings = spec.check({
                        ...configured,
                        report: (message, site, ...args) => ({ message: messages[message], messageArgs: args, ...('type' in site ? { node: site } : site) }),
                        result,
                        lexer,
                        sheet,
                        get sheets() {
                            return sheet.withReferences(result.stylelint.referenceRoots);
                        },
                    });
                    Iterator.from(findings).forEach(({ fix, ...finding }) => {
                        stylelint.utils.report({ ruleName, result, ...finding, ...(fix && { fix }) });
                    });
                },
            });
    };
    return { ruleName, rule: Object.assign(rule, { ruleName, messages, meta: { url: manifest.page(name), ...(spec.fixable === true && { fixable: true }) } }) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineRule };
