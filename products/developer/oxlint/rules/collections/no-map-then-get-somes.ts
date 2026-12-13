import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noMapThenGetSomes = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report mapping to `Option` then collecting with `Array.getSomes` in place of `Array.filterMap`', recommended: 'strict' },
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
                        const { parent } = member;
                        const flowed: readonly ESTree.Node[] = parent?.type === 'CallExpression' && Members.is(sourceCode, parent.callee, { Function: ['flow'] }) ? parent.arguments : [];
                        const subject = step?.subject ?? flowed[flowed.indexOf(member) - 1];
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
