import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNIONS = { Schema: ['Union'] };
const CATCH_ALLS = { Schema: ['Any', 'Unknown', 'Void'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const noCatchAllBeforeUnionMember = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a schema accepting every value listed before other union members',
    messages: { shadowed: '`{{name}}` accepts every value, so later members never decode, list it last' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, UNIONS).flatMap((member) => {
                const listed = Nodes.call(member)?.arguments[0];
                return (listed?.type === 'ArrayExpression' ? listed.elements.slice(0, -1) : []).flatMap((node) => (node !== null && Members.is(sourceCode, node, CATCH_ALLS) ? [{ node, messageId: 'shadowed', data: { name: sourceCode.getText(node) } }] : []));
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noCatchAllBeforeUnionMember };
