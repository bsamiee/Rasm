import type { ESTree, Fix, Variable } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';

// --- [VALUES] --------------------------------------------------------------------------

const CONTINUATIONS = /^[\(+\-\/<\[`]/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Edits = {
    apply: (program: Program, node: ESTree.Node, edits: readonly Fix[]): { readonly type: ESTree.Node['type']; readonly range: Fix['range']; readonly text: string } => ({
        type: edits.some(({ range: [start, end] }) => start === node.range[0] && end === node.range[1]) ? 'Identifier' : node.type,
        range: node.range,
        text: edits.toSorted((left, right) => right.range[0] - left.range[0]).reduce((written, { range: [start, end], text }) => written.slice(0, start - node.range[0]) + text + written.slice(end - node.range[0]), program.text(node)),
    }),
    remove: (program: Program, { range: [start, end] }: ESTree.Node): Fix => ({ range: [start, end + Number(program.source.text[end] === '\n')], text: '' }),
    rename: (program: Program, variable: Variable, text: string): readonly Fix[] =>
        [...new Set(program.reads(variable))].map((read): Fix => {
            const property = Node.as(read.parent, 'Property');
            return { range: read.range, text: property?.shorthand === true ? `${variable.name}: ${text}` : text };
        }),
    inline: (program: Program, declarator: ESTree.VariableDeclarator, use: ESTree.Node): readonly Fix[] | undefined => {
        const { init, parent } = declarator;
        const isOnly = parent.type === 'VariableDeclaration' && parent.declarations.length === 1;
        const declaration = isOnly ? parent : declarator;
        const after = program.source.getTokenAfter(declaration);
        const before = program.source.getTokenBefore(declaration);
        const line = program.source.text[parent.range[1]] === '\n' && (before === null || program.source.text.slice(before.range[1], parent.range[0]).includes('\n')) ? 1 : 0;
        const listed: Fix['range'] = after?.value === ',' ? [declarator.range[0], after.range[1]] : [before?.range[0] ?? declarator.range[0], declarator.range[1]];
        const assign = program.source.getTokenAfter(declarator.id);
        const property = Node.owner(use, 'Property', 'value');
        const joinsStatements = isOnly && after !== null && (after.type === 'String' || (before !== null && before.value !== ';' && (after.type === 'Template' || after.type === 'RegularExpression' || CONTINUATIONS.test(after.value))));
        const startsDirective = init?.type === 'Literal' && typeof init.value === 'string' && use.parent?.type === 'ExpressionStatement';
        const startsTemplate = init?.type === 'TemplateLiteral' && Node.closest(use, Node.is('ExpressionStatement'))?.range[0] === use.range[0];
        const changesClassName = init?.type === 'ClassExpression' && init.id === null && property !== undefined && declarator.id.type === 'Identifier' && Node.key(property) !== declarator.id.name;
        const value = assign?.value === '=' ? program.source.text.slice(assign.range[1], declarator.range[1]).trim() : '';
        const key = Node.key(property) === '__proto__' ? "['__proto__']" : program.text(use);
        return value.length === 0 || joinsStatements || startsDirective || startsTemplate || changesClassName
            ? undefined
            : [
                  { range: isOnly ? [parent.range[0], parent.range[1] + line] : listed, text: '' },
                  { range: use.range, text: property?.shorthand === true ? `${key}: ${value}` : value },
              ];
    },
    keepsComments: (program: Program, edits: readonly Fix[]): boolean => program.source.getAllComments().every((comment) => !edits.some((edit) => Node.contains(edit, comment)) || edits.some(({ text }) => text.includes(program.source.text.slice(...comment.range)))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Edits };
