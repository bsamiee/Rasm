import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENUMERATORS = new Set(['entries', 'getOwnPropertyDescriptors', 'getOwnPropertyNames', 'getOwnPropertySymbols', 'keys', 'values']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noTaggedEnumCopy = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Preserve the constructors that Data.taggedEnum supplies on property access',
    messages: {
        copy: 'Data.taggedEnum has no own constructors to enumerate. Read the named cases directly',
        overwrite: 'Data.taggedEnum interprets reads of the added properties as case constructors. Keep the helpers separate',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Data: ['taggedEnum'] })
                .flatMap((member) => {
                    const call = Nodes.call(member);
                    return call !== undefined && Members.isCore(sourceCode, member, { Data: ['taggedEnum'] }) ? Scopes.uses(sourceCode, call) : [];
                })
                .flatMap((node) => {
                    const { parent } = node;
                    const assignment = parent?.type === 'AssignmentExpression' && parent.right === node ? parent.left : undefined;
                    const pattern = parent?.type === 'VariableDeclarator' ? parent.id : assignment;
                    const rest = pattern?.type === 'ObjectPattern' && pattern.properties.some(Nodes.is('RestElement'));
                    const spread = parent?.type === 'SpreadElement' && parent.parent.type === 'ObjectExpression';
                    const call = parent?.type === 'CallExpression' ? parent : undefined;
                    const receiver = call?.callee.type === 'MemberExpression' ? call.callee.object : undefined;
                    const name = Nodes.key(call?.callee);
                    const first = call?.arguments[0] === node;
                    const object = receiver !== undefined && Scopes.isGlobal(sourceCode, receiver, 'Object');
                    const reflect = receiver !== undefined && Scopes.isGlobal(sourceCode, receiver, 'Reflect');
                    const assign = object && name === 'assign' && call !== undefined && call.arguments.length > 1;
                    const enumerate = first && name !== undefined && (object ? ENUMERATORS.has(name) : reflect && name === 'ownKeys');
                    const sources = assign && first ? call.arguments.slice(1) : [];
                    const writes = sources.some((source) => {
                        const origin = Scopes.origin(sourceCode, source, 'unescaped');
                        const value = Scopes.value(sourceCode, origin);
                        return origin?.type === 'ObjectExpression' ? origin.properties.length > 0 : value === undefined || (typeof value.value === 'string' && value.value.length > 0);
                    });
                    const property = parent?.type === 'MemberExpression' && parent.object === node ? parent : undefined;
                    const memberWrite = property?.parent.type === 'AssignmentExpression' && property.parent.left === property;
                    const define = first && (object || reflect) && name === 'defineProperty' && call.arguments.length === 3;
                    const overwrite = writes || define || memberWrite;
                    return overwrite || (assign && !first) || spread || rest || enumerate ? [{ node, messageId: overwrite ? 'overwrite' : 'copy' }] : [];
                }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noTaggedEnumCopy };
