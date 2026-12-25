import type { Lexer } from 'css-tree';
import { Array, Option, Predicate, type Record, Schema, Struct } from 'effect';
import type { Node, Root } from 'postcss';
import stylelint, { type Plugin, type PostcssResult, type Problem, type RuleMessages } from 'stylelint';
import { Stylesheet } from '#/ast/stylesheet';
import { manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const HOST_OPTIONS = ['severity', 'message', 'url', 'reportDisables', 'disableFix'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Decoder = Schema.Top & { readonly DecodingServices: never };
type Arguments = NonNullable<Problem['messageArgs']>;
type Site = Node | (Pick<Problem, 'fix'> & { readonly node: Node; readonly index?: number; readonly endIndex?: number });

// --- [OPERATIONS] ----------------------------------------------------------------------

const defineRule = <const M extends RuleMessages, F extends Record.ReadonlyRecord<string, Decoder>, P extends Decoder = Schema.Never>(
    name: string,
    spec: {
        readonly fixable?: true;
        readonly messages: M;
        readonly primary?: P;
        readonly options: F;
        readonly check: (scope: {
            readonly found: <K extends keyof M>(message: K, site: Site, ...args: M[K] extends (...args: infer A extends Arguments) => string ? A : []) => { readonly message: keyof M; readonly site: Site; readonly args: Arguments };
            readonly result: PostcssResult;
            readonly sheet: Stylesheet;
            readonly references: readonly Stylesheet[];
            readonly registry: Stylesheet['registry'];
            readonly lexer: Lexer;
            readonly options: Schema.Struct<F>['Type'];
            readonly primary: P['Type'] | true;
        }) => Iterable<{ readonly message: keyof M; readonly site: Site; readonly args: Arguments }>;
    },
): Extract<Plugin, { ruleName: string }> => {
    const ruleName = `${manifest.namespace}/${name}` as const;
    const messages = stylelint.utils.ruleMessages(ruleName, spec.messages);
    const decodePrimary = spec.primary === undefined ? undefined : Schema.decodeUnknownOption(spec.primary);
    const decodeOptions = Schema.decodeUnknownOption(Schema.Struct(spec.options), { onExcessProperty: 'error' });
    return {
        ruleName,
        rule: Object.assign(
            (actual: unknown, secondary: unknown) => {
                const primary: Option.Option<P['Type'] | true> = actual === true ? Option.some(actual) : (decodePrimary?.(actual) ?? Option.none());
                const options = decodeOptions(Predicate.isObject(secondary) ? Struct.omit(secondary, HOST_OPTIONS) : (secondary ?? {}));
                return (root: Root, result: PostcssResult) => {
                    const { referenceRoots } = result.stylelint;
                    const isValid = stylelint.utils.validateOptions(result, ruleName, { actual, possible: () => Option.isSome(primary) }, { actual: secondary, possible: () => Option.isSome(options), optional: true });
                    const lexer = Option.liftPredicate(result.stylelint.lexer, (value): value is Lexer => isValid && Predicate.hasProperty(value, 'matchType'));
                    Array.fromOption(Option.all({ primary, options, lexer }))
                        .flatMap((configured) => [
                            ...spec.check({
                                ...configured,
                                found: (message, site, ...args) => ({ message, site, args }),
                                result,
                                sheet: Stylesheet.of(root, result.stylelint),
                                get references() {
                                    return referenceRoots.filter(({ source }) => source?.input.file === undefined || source.input.file !== root.source?.input.file).map((reference) => Stylesheet.of(reference));
                                },
                                get registry() {
                                    return this.sheet.resolve(referenceRoots);
                                },
                            }),
                        ])
                        .forEach(({ message, site, args }) => {
                            stylelint.utils.report({ ruleName, result, message: messages[message], messageArgs: [...args], ...('node' in site ? site : { node: site }) });
                        });
                };
            },
            { ruleName, messages, meta: { url: manifest.page(name), ...(spec.fixable === true && { fixable: true }) } },
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineRule };
