import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILDERS = ['Array', 'Literals', 'NonEmptyArray', 'Record', 'Struct', 'TaggedStruct', 'TaggedUnion', 'Tuple', 'Union', 'fromJsonString'];
const LAZY = /^(?:memoize|suspend)$/u;
const QUERIES = ['findAll', 'findNonEmpty', 'findOne', 'findOneOption', 'void'];

// --- [COMPOSITION] ---------------------------------------------------------------------

const noFunctionScopedSchema = defineRule({
    meta: {
        type: 'problem',
        messages: {
            rebuilt: '`{{name}}` reads nothing from its function and compiles again on each call, declare it at module scope',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const isBuilder = (node: ESTree.Node | null | undefined): boolean => {
            const callee = node?.type === 'CallExpression' ? node.callee : undefined;
            return Members.is(sourceCode, callee, { Schema: BUILDERS }) || Members.is(sourceCode, callee?.type === 'CallExpression' ? callee.callee : callee, { SqlSchema: QUERIES });
        };
        const isEnclosed = (node: ESTree.Node): boolean => {
            const { parent } = node;
            return parent !== null && (isBuilder(parent) || (parent.type === 'CallExpression' && LAZY.test(Nodes.key(parent.callee) ?? '')) || isEnclosed(parent));
        };
        return {
            Program: () =>
                Members.uses(sourceCode, { Schema: BUILDERS, SqlSchema: QUERIES }).forEach((member) => {
                    const call = [member.parent?.parent, member.parent].find(isBuilder) ?? null;
                    const enclosing = call === null ? undefined : Nodes.closest(call, Nodes.isCallable);
                    if (
                        call === null ||
                        enclosing === undefined ||
                        Nodes.closest(enclosing, (outer): outer is ESTree.CallExpression => outer.type === 'CallExpression' && (Nodes.key(outer.callee) === 'mapFields' || Members.is(sourceCode, outer.callee.type === 'CallExpression' ? outer.callee.callee : outer.callee, { Schema: /./u }))) !== undefined ||
                        isEnclosed(call) ||
                        /\b(?:this|yield|await)\b/u.test(sourceCode.getText(call))
                    ) {
                        return;
                    }
                    if (Scopes.references(sourceCode, call).every(({ resolved }) => resolved === null || Scopes.isModuleLevel(resolved) || resolved.identifiers.every((identifier) => Nodes.contains(call, identifier)))) {
                        context.report({ node: call, messageId: 'rebuilt', data: { name: sourceCode.getText(member) } });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFunctionScopedSchema };
