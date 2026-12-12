import { Array, Option, Predicate, Record, Schema } from 'effect';
import type { Node, Root } from 'postcss';
import stylelint, { type Plugin, type PostcssResult, type Rule, type RuleContext, type RuleMessages, type RuleMeta } from 'stylelint';

// --- [TYPES] ---------------------------------------------------------------------------

type Finding<M extends RuleMessages> = {
    readonly node: Node;
    readonly message: keyof M;
    readonly args: readonly (string | number)[];
    readonly span?: { readonly start: number; readonly end: number };
    readonly fix?: { readonly apply: () => void; readonly node?: Node };
};

type SyncSchema = Schema.Top & { readonly DecodingServices: never; readonly EncodingServices: never };

// --- [OPERATIONS] ----------------------------------------------------------------------

const defineRule = <const M extends RuleMessages, P extends SyncSchema, S extends Record.ReadonlyRecord<string, SyncSchema>, C>(spec: {
    readonly name: string;
    readonly messages: M;
    readonly meta: RuleMeta;
    readonly primary: P;
    readonly secondary: S;
    readonly primaryOptionArray?: boolean;
    readonly prepare: (primary: P['Type'], secondary: Schema.Struct<S>['Type']) => C;
    readonly check: (ctx: { readonly root: Root; readonly result: PostcssResult; readonly config: C; readonly context: RuleContext }) => readonly Finding<M>[];
}): Plugin => {
    const messages = stylelint.utils.ruleMessages(spec.name, spec.messages);
    const decodePrimary = Schema.decodeUnknownOption(spec.primary);
    const decodeSecondary = Schema.decodeUnknownOption(Schema.Struct(spec.secondary));
    const secondaryKeys = { severity: [() => true], ...Record.map(spec.secondary, () => [() => true]) };

    const rule: Rule = Object.assign(
        (primary: unknown, secondary: unknown, context: RuleContext) => {
            const decodedPrimary = decodePrimary(primary);
            const decodedSecondary =
                secondary === undefined ? decodeSecondary({}) : Option.liftPredicate(secondary, (value): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null)).pipe(Option.flatMap(decodeSecondary));
            const compiled = Option.all([decodedPrimary, decodedSecondary]).pipe(Option.map(([validPrimary, validSecondary]) => spec.prepare(validPrimary, validSecondary)));

            return (root: Root, result: PostcssResult) => {
                const valid = stylelint.utils.validateOptions(result, spec.name, { actual: primary, possible: () => Option.isSome(decodedPrimary) }, { actual: secondary, possible: secondaryKeys, optional: true }, { actual: secondary, possible: () => Option.isSome(decodedSecondary), optional: true });
                const findings = valid ? Option.map(compiled, (config) => spec.check({ root, result, config, context })).pipe(Option.getOrElse(Array.empty<Finding<M>>)) : Array.empty<Finding<M>>();

                findings.forEach((finding) => {
                    stylelint.utils.report({
                        ruleName: spec.name,
                        result,
                        node: finding.node,
                        message: messages[finding.message],
                        messageArgs: [...finding.args],
                        ...(finding.span !== undefined && { index: finding.span.start, endIndex: finding.span.end }),
                        ...(finding.fix !== undefined && {
                            fix: { apply: finding.fix.apply, node: finding.fix.node ?? finding.node },
                        }),
                    });
                });
            };
        },
        {
            ruleName: spec.name,
            messages,
            meta: spec.meta,
            ...(spec.primaryOptionArray === true && { primaryOptionArray: true }),
        },
    );

    return stylelint.createPlugin(spec.name, rule);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineRule };
