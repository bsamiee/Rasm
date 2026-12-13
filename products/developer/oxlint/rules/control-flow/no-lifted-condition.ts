import { defineRule, type ESTree, type Fixer } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOOSE = new Set<ESTree.Node['type']>(['ArrowFunctionExpression', 'AssignmentExpression', 'ConditionalExpression', 'SequenceExpression', 'YieldExpression']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLiftedCondition = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report a plain value lifted into an effect or `Option` only to be tested', recommended: 'recommended' },
        hasSuggestions: true,
        messages: {
            when: '`{{test}}` is a plain value lifted into an effect to be tested, choose between the effects with a ternary on it (`{{test}} ? effect : Effect.void`), and keep `Effect.when` for a condition that is itself an effect',
            filter: '`{{test}}` is a plain value lifted into an effect to be filtered, choose between the effects with a ternary on the predicate applied to it',
            ignored: 'The test never reads the value it is given, choose with a ternary over the test itself',
            replace: 'Replace with `{{replacement}}`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const text = (node: ESTree.Node | undefined) => sourceCode.getText(node);
        const owner = (member: ESTree.Node) => (member.type === 'MemberExpression' ? text(member.object) : undefined);
        const suggest = (target: ESTree.Node, replacement: string | undefined) => (replacement === undefined ? [] : [{ messageId: 'replace', data: { replacement }, fix: (fixer: Fixer) => fixer.replaceText(target, replacement) }]);
        const branch = ({ member, step: { node, subject }, test }: { readonly member: ESTree.Node; readonly step: NonNullable<ReturnType<typeof Pipes.applied>>; readonly test: ESTree.Node }) => {
            const { parent } = node;
            const isPipe = parent?.type === 'CallExpression' && Nodes.key(parent.callee) === 'pipe' && parent.arguments.length === 1;
            const target = isPipe ? parent : node;
            const run = target.parent;
            const condition = LOOSE.has(test.type) ? `(${text(test)})` : text(test);
            const namespace = owner(member);
            return suggest(target, namespace !== undefined && run?.type === 'YieldExpression' && run.delegate && run.parent.type === 'ExpressionStatement' ? `(${condition} ? ${text(subject)} : ${namespace}.void)` : undefined);
        };
        return {
            Program: () => {
                const lifted = Members.uses(sourceCode, { Effect: ['filterOrElse', 'filterOrFail', 'when'] }).flatMap((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const isWhen = Nodes.key(member) === 'when';
                    const effect = isWhen ? step?.rest[0] : step?.subject;
                    const test = effect?.type === 'CallExpression' && Members.is(sourceCode, effect.callee, { Effect: ['succeed'] }) ? effect.arguments[0] : undefined;
                    return step === undefined || test === undefined ? [] : [{ node: step.node, messageId: isWhen ? 'when' : 'filter', data: { test: text(test) }, suggest: isWhen ? branch({ member, step, test }) : [] }];
                });
                const ignored = Members.uses(sourceCode, { Option: ['liftPredicate'], Result: ['liftPredicate'] }).flatMap((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const lifter = Members.of(sourceCode, member)?.module;
                    const test = step?.rest[0];
                    const isIgnored = step?.rest.length === (lifter === 'Option' ? 1 : 2) && Nodes.isCallable(test) && test.params.length === 0;
                    const namespace = lifter === 'Option' && step?.node.type === 'CallExpression' && step.node.arguments[0] === step.subject ? owner(member) : undefined;
                    const condition = Nodes.returned(test);
                    return isIgnored ? [{ node: step.node, messageId: 'ignored', suggest: suggest(step.node, namespace !== undefined && condition !== undefined ? `(${text(condition)} ? ${namespace}.some(${text(step.subject)}) : ${namespace}.none())` : undefined) }] : [];
                });
                const constant = Members.uses(sourceCode, { Function: ['constant'] })
                    .map(({ parent }) => parent)
                    .filter((held) => held?.parent?.type === 'CallExpression' && held.parent.arguments[0] === held && Members.is(sourceCode, held.parent.callee, { Match: ['when'] }))
                    .map((held) => ({ node: held?.parent ?? sourceCode.ast, messageId: 'ignored' }));
                [...lifted, ...ignored, ...constant].forEach((finding) => context.report(finding));
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLiftedCondition };
