import { defineRule, type ESTree, type SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const priorInFlow = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node | undefined => {
    const { parent } = node;
    const steps: readonly ESTree.Node[] = parent?.type === 'CallExpression' && Members.is(sourceCode, parent.callee, { Function: ['flow'] }) ? parent.arguments : [];
    return steps[steps.indexOf(node) - 1];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noMapThenGetSomes = defineRule({
    meta: {
        type: 'problem',
        messages: {
            twoPass: 'Mapping to `Option` and collecting with `Array.getSomes` walks the list twice, fuse both steps into `Array.filterMap`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Array: ['getSomes'] })
                    .flatMap((member) => {
                        const step = Pipes.applied(sourceCode, member);
                        const subject = step?.subject ?? priorInFlow(sourceCode, member);
                        const isMap =
                            subject?.type === 'CallExpression' &&
                            (Members.is(sourceCode, subject.callee.type === 'CallExpression' ? subject.callee.callee : subject.callee, { Array: ['map'] }) || (subject.callee.type === 'MemberExpression' && Nodes.key(subject.callee) === 'map' && Members.of(sourceCode, subject.callee) === undefined));
                        return isMap ? [step?.node ?? member] : [];
                    })
                    .forEach((node) => context.report({ node, messageId: 'twoPass' })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noMapThenGetSomes };
