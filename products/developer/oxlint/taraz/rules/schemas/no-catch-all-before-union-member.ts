import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNIONS = { Schema: ['Union'] };
const CATCH_ALLS = { Schema: ['Any', 'Unknown', 'Void'] };
const UNREACHABLE = { Schema: ['Never'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const noCatchAllBeforeUnionMember = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a schema accepting every value listed before other union members',
    messages: { shadowed: 'Place `{{name}}` after the specific schemas it prevents from decoding' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, UNIONS).flatMap((member) => {
                const [members, options] = Nodes.call(member)?.arguments ?? [];
                const listed = Scopes.origin(sourceCode, members, 'unescaped');
                const mode = Scopes.property(sourceCode, options, 'mode');
                const known = Scopes.value(sourceCode, mode);
                const anyOf = options === undefined || mode === null || (known !== undefined && (known.value === undefined || known.value === 'anyOf')) || Scopes.isGlobal(sourceCode, options, 'undefined');
                const last = listed?.type === 'ArrayExpression' && anyOf ? listed.elements.findLastIndex((node) => node !== null && node.type !== 'SpreadElement' && !Members.is(sourceCode, Scopes.origin(sourceCode, node), UNREACHABLE)) : -1;
                return listed?.type === 'ArrayExpression' && last > 0
                    ? listed.elements.slice(0, last).flatMap((node) => (node !== null && Members.is(sourceCode, Scopes.origin(sourceCode, node), CATCH_ALLS) ? [{ node, messageId: 'shadowed', data: { name: sourceCode.getText(node) } }] : []))
                    : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noCatchAllBeforeUnionMember };
