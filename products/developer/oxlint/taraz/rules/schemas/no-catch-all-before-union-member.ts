import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNIONS = { Schema: ['Union'] };
const CATCH_ALLS = { Schema: ['Any', 'Unknown', 'Void'] };
const UNREACHABLE = { Schema: ['Never'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternatives = (sourceCode: SourceCode, input: ESTree.Node | undefined, visited: ReadonlySet<ESTree.Node> = new Set()): readonly ESTree.Node[] => {
    const listed = Scopes.origin(sourceCode, input, 'unescaped');
    return listed?.type === 'ArrayExpression' && !visited.has(listed) ? listed.elements.flatMap((node) => (node?.type === 'SpreadElement' ? alternatives(sourceCode, node.argument, new Set([...visited, listed])) : (node ?? []))) : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noCatchAllBeforeUnionMember = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a schema accepting every value listed before other union members',
    messages: { shadowed: 'Place `{{name}}` after the specific schemas it prevents from decoding' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, UNIONS).flatMap((member) => {
                const [members, options] = Nodes.call(member)?.arguments ?? [];
                const mode = Scopes.property(sourceCode, options, 'mode');
                const known = Scopes.value(sourceCode, mode);
                const anyOf = options === undefined || mode === null || (known !== undefined && (known.value === undefined || known.value === 'anyOf')) || Scopes.isGlobal(sourceCode, options, 'undefined');
                const listed = anyOf && Members.isCore(sourceCode, member, UNIONS) ? alternatives(sourceCode, members) : [];
                const last = listed.findLastIndex((node) => !Members.isCore(sourceCode, Scopes.origin(sourceCode, node), UNREACHABLE));
                return last > 0 ? listed.slice(0, last).flatMap((node) => (Members.isCore(sourceCode, Scopes.origin(sourceCode, node), CATCH_ALLS) ? [{ node, messageId: 'shadowed', data: { name: sourceCode.getText(node) } }] : [])) : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noCatchAllBeforeUnionMember };
