import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STEPS = ['annotate', 'brand', 'check', 'encodeKeys', 'mapFields'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const types = (name: ESTree.Node | undefined): readonly ESTree.Node[] => {
    const query = name?.parent;
    const isTypeOnly = query?.type === 'TSQualifiedName' && query.right.name === 'Type' && query.parent.type === 'TSTypeQuery' && !(query.parent.parent.type === 'TSUnionType' && query.parent.parent.parent.type === 'TSTypeAliasDeclaration');
    return isTypeOnly ? [query] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferSchemaOpaque = defineRule({
    meta: {
        type: 'problem',
        messages: {
            paired: '`{{name}}` names a schema while its type is spelled apart, declare one class with `Schema.Opaque` that is both',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const isStep = (node: ESTree.Node) => node.type === 'CallExpression' && Members.is(sourceCode, node.callee, { Schema: STEPS });
        const whole = (node: ESTree.Node): ESTree.Node => {
            const { parent } = node;
            const call = parent?.type === 'MemberExpression' && parent.object === node ? parent.parent : parent;
            if (call?.type !== 'CallExpression') {
                return node;
            }
            const key = Nodes.key(call.callee) ?? '';
            const isPiped = call.arguments[0] === node && Members.is(sourceCode, call.callee, { Function: ['pipe'] }) && call.arguments.slice(1).every(isStep);
            const isChained = call.arguments[0] !== node && (STEPS.includes(key) || (key === 'pipe' && call.arguments.every(isStep)));
            const isKept = isPiped || isChained || (call.arguments[0] === node && isStep(call));
            return isKept ? whole(call) : node;
        };
        return {
            Program: () =>
                Members.uses(sourceCode, { Schema: ['Struct', 'StructWithRest', 'TaggedStruct'] }).forEach(({ parent }) => {
                    const holder = parent?.type === 'CallExpression' ? whole(parent).parent : null;
                    if (parent === null || holder === null || /\bsuspend\b/u.test(sourceCode.getText(parent))) {
                        return;
                    }
                    if (holder.type === 'VariableDeclarator' && holder.id.type === 'Identifier' && holder.parent.parent?.type !== 'BlockStatement') {
                        const { name } = holder.id;
                        sourceCode
                            .getDeclaredVariables(holder)
                            .flatMap(Scopes.reads)
                            .flatMap(types)
                            .forEach((node) => context.report({ node, messageId: 'paired', data: { name } }));
                    }
                    const owner = holder.type === 'PropertyDefinition' && holder.static ? holder.parent.parent : undefined;
                    const key = Nodes.key(holder);
                    if (owner?.type === 'ClassDeclaration' && key !== undefined) {
                        sourceCode
                            .getDeclaredVariables(owner)
                            .flatMap(Scopes.reads)
                            .flatMap((read) => (Nodes.key(read.parent) === key ? types(read.parent ?? undefined) : []))
                            .forEach((node) => context.report({ node, messageId: 'paired', data: { name: `${owner.id?.name}.${key}` } }));
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferSchemaOpaque };
