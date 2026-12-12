import { type FunctionNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { Number, Option, type Record, Schema } from 'effect';
import type { Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DASHED_FN_CALL = /--[a-z0-9_-]+\(/iu;
const SKIP_DECISIONS: Record.ReadonlyRecord<string, { readonly recurse: false }> = { url: { recurse: false }, attr: { recurse: false } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const checkCall = (fn: FunctionNode, resolved: ReturnType<typeof Sheet.resolve>, ctx: { readonly name: string; readonly node: Declaration; readonly offset: number }) => {
    const raw = Values.span(fn);
    const report = (message: 'unknown' | 'invalidArgs' | 'invalidArity', ...args: (string | number)[]) => [{ node: ctx.node, message, args, span: { start: ctx.offset + raw.start, end: ctx.offset + raw.end } }];
    return Option.match(resolved.getFunction(ctx.name), {
        onNone: () => report('unknown', ctx.name),
        onSome: ({ minArgs, maxArgs }) => {
            const parsed = fn.value.some((item) => !isWhiteSpaceOrCommentNode(item)) ? parseDashedFunctionArguments([...fn.value]) : [];
            const expected = minArgs === maxArgs ? minArgs : `${minArgs}..${maxArgs}`;
            const arityReport = parsed !== false && !Number.between(parsed.length, { minimum: minArgs, maximum: maxArgs }) ? report('invalidArity', ctx.name, parsed.length, expected) : [];
            return parsed === false ? report('invalidArgs', ctx.name) : arityReport;
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownFunctions = defineRule({
    name: 'rasm/no-unknown-functions',
    messages: {
        unknown: (name: string) => `Unexpected unknown custom function "${name}()"`,
        invalidArity: (name: string, actual: number, expected: string) => `Custom function "${name}()" expects ${expected} argument(s), received ${actual}`,
        invalidArgs: (name: string) => `Custom function "${name}()" has malformed arguments`,
    },
    meta: { url: 'https://drafts.csswg.org/css-mixins-1/#function-rule' },
    primary: Schema.Literal(true),
    secondary: { ignoreFunctions: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey) },
    prepare: (_primary, secondary) => ({ ignoreFunction: Values.compileMatcher(secondary.ignoreFunctions ?? []) }),
    check: ({ root, result, config }) => {
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);
        return Sheet.index(root)
            .declarations.filter((decl) => DASHED_FN_CALL.test(decl.value))
            .flatMap((node) => {
                const offset = Values.declarationOffset(node);
                return Values.collect(Values.parseDecl(node), (item) =>
                    Values.matchNode(item, {
                        onFunction: (fn) => {
                            const name = fn.getName();
                            return SKIP_DECISIONS[name.toLowerCase()] ?? (name.startsWith('--') && !config.ignoreFunction(name) ? { emit: checkCall(fn, resolved, { name, node, offset }), recurse: true } : {});
                        },
                        onOther: () => ({}),
                    }),
                );
            });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownFunctions };
