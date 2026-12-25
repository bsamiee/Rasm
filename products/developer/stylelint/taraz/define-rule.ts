import type { Lexer } from 'css-tree';
import { Array, Option, Predicate, type Record, Result, Schema, Struct } from 'effect';
import type { Node, Root } from 'postcss';
import stylelint, { type FixObject, type Plugin, type PostcssResult, type Problem, type RuleMessages } from 'stylelint';
import { Stylesheet } from '#/ast/stylesheet';
import { manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const HOST_OPTIONS = ['severity', 'message', 'url', 'reportDisables', 'disableFix'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Decoder = Schema.Top & { readonly DecodingServices: never };
type Site = Pick<Problem, 'node'> & { readonly index?: number; readonly endIndex?: number; readonly fix?: FixObject | undefined };
type Finding = Site & Pick<Problem, 'message' | 'messageArgs'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const defineRule = <const M extends RuleMessages, F extends Record.ReadonlyRecord<string, Decoder>, P extends Decoder = Schema.Never>(
    name: string,
    spec: {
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
            readonly options: Schema.Struct<F>['Type'];
            readonly primary: P['Type'] | true;
        }) => Iterable<Finding>;
    },
): Extract<Plugin, { ruleName: string }> => {
    const ruleName = `${manifest.namespace}/${name}` as const;
    const messages = stylelint.utils.ruleMessages(ruleName, spec.messages);
    const decodePrimary = Schema.decodeUnknownResult(spec.primary === undefined ? Schema.Literal(true) : Schema.Union([Schema.Literal(true), spec.primary]), { errors: 'all' });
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
                        .flatMap((configured) => [
                            ...spec.check({
                                ...configured,
                                report: (message, site, ...args) => ({ message: messages[message], messageArgs: args, ...('type' in site ? { node: site } : site) }),
                                result,
                                sheet,
                                get sheets() {
                                    return [sheet, ...referenceRoots.filter(({ source }) => source?.input.file === undefined || source.input.file !== root.source?.input.file).map((reference) => Stylesheet.of(reference))];
                                },
                            }),
                        ])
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
