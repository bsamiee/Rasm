import { defineRule, type ESTree, type Fixer } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLiftedCondition = defineRule({
    meta: {
        type: 'suggestion',
        fixable: 'code',
        messages: {
            effect: '`{{test}}` is a plain value lifted into an effect to be tested, write `if ({{test}}) { … }` in the generator, or choose between two effects with a ternary',
            ignored: 'The test never reads the value it is given, choose with a ternary over the test itself',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const text = (node: ESTree.Node | undefined) => sourceCode.getText(node);
        const branch = (fixer: Fixer, { node: { parent }, subject }: NonNullable<ReturnType<typeof Pipes.applied>>, test: string) => {
            const isPipe = parent?.type === 'CallExpression' && Nodes.key(parent.callee) === 'pipe' && parent.arguments.length === 1;
            const run = isPipe ? parent.parent : parent;
            return run?.type === 'YieldExpression' && run.parent.type === 'ExpressionStatement' ? fixer.replaceText(run.parent, `if (${test}) {\n    yield* ${text(subject)};\n}`) : null;
        };
        return {
            Program: () => {
                Members.uses(sourceCode, { Effect: ['filterOrElse', 'filterOrFail', 'when'] }).forEach((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const isWhen = Nodes.key(member) === 'when';
                    const lifted = isWhen ? step?.rest[0] : step?.subject;
                    if (step !== undefined && lifted?.type === 'CallExpression' && Members.is(sourceCode, lifted.callee, { Effect: ['succeed'] })) {
                        const test = text(lifted.arguments[0]);
                        context.report({ node: step.node, messageId: 'effect', data: { test }, fix: (fixer) => (isWhen ? branch(fixer, step, test) : null) });
                    }
                });
                Members.uses(sourceCode, { Option: ['liftPredicate'], Result: ['liftPredicate'] }).forEach((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const lifter = Members.of(sourceCode, member)?.module;
                    const test = step?.rest[0];
                    if (step === undefined || step.rest.length !== (lifter === 'Option' ? 1 : 2) || !Nodes.isCallable(test) || test.params.length > 0) {
                        return;
                    }
                    const isOption = lifter === 'Option' && step.node.type === 'CallExpression' && step.node.arguments[0] === step.subject;
                    const condition = Nodes.returned(test);
                    context.report({ node: step.node, messageId: 'ignored', fix: (fixer) => (isOption && condition !== undefined ? fixer.replaceText(step.node, `(${text(condition)} ? Option.some(${text(step.subject)}) : Option.none())`) : null) });
                });
                Members.uses(sourceCode, { Function: ['constant'] })
                    .map(({ parent }) => parent)
                    .filter((constant) => constant?.parent?.type === 'CallExpression' && constant.parent.arguments[0] === constant && Members.is(sourceCode, constant.parent.callee, { Match: ['when'] }))
                    .forEach((constant) => context.report({ node: constant?.parent ?? sourceCode.ast, messageId: 'ignored' }));
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLiftedCondition };
