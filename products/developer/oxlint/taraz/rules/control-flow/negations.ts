import type { Context, ESTree } from '@oxlint/plugins';
import { type Edit, Edits } from '#/ast/edits';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STATEMENT_STARTS = /^(?:\{|(?:async )?function\b|class\b|let \[)/u;
const isBooleanParent = Nodes.is('ConditionalExpression', 'DoWhileStatement', 'ForStatement', 'IfStatement', 'LogicalExpression', 'UnaryExpression', 'WhileStatement');
const isControl = Nodes.is('ConditionalExpression', 'DoWhileStatement', 'ForStatement', 'IfStatement', 'WhileStatement');

// --- [OPERATIONS] ----------------------------------------------------------------------

const isNot = (node: ESTree.Node): node is ESTree.UnaryExpression => node.type === 'UnaryExpression' && node.operator === '!';

const hasNegation = (node: ESTree.Expression): boolean => (isNot(node) ? !isNot(node.argument) || hasNegation(node.argument.argument) : node.type === 'LogicalExpression' && (hasNegation(node.left) || hasNegation(node.right)));

const testsTruth = (node: ESTree.Node): boolean => {
    const { parent } = node;
    const passes = parent?.type === 'ConditionalExpression' || (parent?.type === 'LogicalExpression' && parent.operator !== '??') || (parent?.type === 'SequenceExpression' && parent.expressions.at(-1) === node);
    return parent !== null && ((isControl(parent) && parent.test === node) || isNot(parent) || (parent.type === 'SequenceExpression' && !passes) || (passes && testsTruth(parent)));
};

const mixed = (node: ESTree.Expression): boolean => node.type === 'LogicalExpression' && (node.start === node.parent.start || node.end === node.parent.end) && (node.operator !== '||' || mixed(node.left) || mixed(node.right));

// --- [COMPOSITION] ---------------------------------------------------------------------

const distribution = (operator: '&&' | '||') =>
    ({
        type: 'suggestion',
        description: `Distribute negation over a ${operator === '&&' ? 'conjunction' : 'disjunction'}`,
        messages: { negated: { fix: `Negate each side and join them with \`${operator === '&&' ? '||' : '&&'}\`` } },
        check: {
            [`UnaryExpression[operator="!"][argument.type="LogicalExpression"][argument.operator="${operator}"]`]: (node: ESTree.UnaryExpression & { readonly argument: ESTree.LogicalExpression }, { sourceCode, options: [option] }: Context) => {
                const { argument, parent } = node;
                const enforce = typeof option === 'object' && option !== null && 'enforceForMixedOperators' in option && option['enforceForMixedOperators'] === true;
                const isBoolean = isBooleanParent(parent) || (parent.type === 'BinaryExpression' && Nodes.isBoolean(parent)) || (parent.type === 'CallExpression' && Scopes.isGlobal(sourceCode, parent.callee, 'Boolean'));
                const isEligible = operator === '&&' || enforce || (!mixed(argument.left) && !mixed(argument.right));
                const isJoined = sourceCode.getTokenBefore(node)?.range[1] === node.range[0] && /[$\p{ID_Continue}]$/u.test(sourceCode.text.slice(0, node.range[0]));
                const keeps =
                    Edits.encloses(node, operator === '&&' ? '||' : '&&') ||
                    STATEMENT_STARTS.test(
                        sourceCode
                            .getTokens(argument)
                            .slice(0, 2)
                            .map(({ value }) => value)
                            .join(' '),
                    );
                const isFixable = !Edits.opens(sourceCode, node) && sourceCode.text[node.range[0] + 1] === '(';
                const edits: Edit[] = [{ range: [node.range[0], node.range[0] + 1], text: isJoined ? ' ' : '' }, ...Edits.negate(sourceCode, argument, { operator, truth: testsTruth(node), keeps })];
                return isEligible && !isNot(parent) && (isBoolean || !hasNegation(argument)) ? [{ node, messageId: 'negated' as const, to: isFixable ? () => edits : undefined }] : [];
            },
        },
    }) as const;

const negations = Rule.family(import.meta.url, {
    'no-negated-conjunction': distribution('&&'),
    'no-negated-disjunction': { ...distribution('||'), schema: [{ type: 'object', properties: { enforceForMixedOperators: { type: 'boolean' } }, additionalProperties: false }] },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { negations };
