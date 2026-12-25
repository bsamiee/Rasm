import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import type { ESTree, FixFn, Fixer, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { type Edit, Edits } from '#/ast/edits';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [VALUES] --------------------------------------------------------------------------

const TYPES: ReadonlySet<ESTree.Node['type']> = new Set(['ClassDeclaration', 'ClassExpression', 'TSEnumDeclaration', 'TSInferType', 'TSInterfaceDeclaration', 'TSMappedType', 'TSModuleDeclaration', 'TSTypeAliasDeclaration', 'TSTypeParameter']);
const CAMEL = /^[a-z][\dA-Za-z]*$/v;
const PASCAL = /^(?:[A-Z]|[A-Z][\dA-Z]*[a-z][\dA-Za-z]*)$/v;
const VALUES = { casing: 'camelCase or PascalCase', patterns: [CAMEL, PASCAL] };
const KINDS: readonly { readonly kind: string; readonly casing: string; readonly patterns: readonly RegExp[]; readonly holds: (variable: Variable) => boolean }[] = [
    { kind: 'type', casing: 'PascalCase', patterns: [/^[A-Z][\dA-Za-z]*$/v], holds: ({ defs }) => defs.every(({ node }) => TYPES.has(node.type)) },
    { kind: 'function', ...VALUES, holds: ({ defs }) => defs.some(({ node }) => node.type === 'FunctionDeclaration' || Nodes.isCallable(Nodes.constant(node)?.init)) },
    { kind: 'module value', casing: 'camelCase, PascalCase, or UPPER_SNAKE_CASE', patterns: [CAMEL, PASCAL, /^[A-Z][\dA-Z]*(?:_[\dA-Z]+)*$/v], holds: ({ scope }) => scope.type === 'module' || scope.type === 'global' },
];
const LOCAL = { kind: 'local', ...VALUES };
const PRIMITIVES: ReadonlySet<ESTree.TSType['type']> = new Set(['TSBigIntKeyword', 'TSBooleanKeyword', 'TSNeverKeyword', 'TSNullKeyword', 'TSNumberKeyword', 'TSObjectKeyword', 'TSStringKeyword', 'TSSymbolKeyword', 'TSUndefinedKeyword', 'TSUnknownKeyword', 'TSVoidKeyword']);
const SIMPLE_SCHEMAS = { Schema: ['Array', 'Literal', 'Literals', 'NonEmptyArray', 'NullOr', 'Option', 'UndefinedOr', 'optional', 'optionalKey'] };
const TABLE_RUNNERS = new Set(['each', 'for']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isLoop = Nodes.is('DoWhileStatement', 'ForInStatement', 'ForOfStatement', 'ForStatement', 'WhileStatement');
const isQuery = Nodes.is('TSTypeQuery');
const isThis = Nodes.is('TSThisType');
const isConditionalType = Nodes.is('TSConditionalType');
const isAmbient = (node: ESTree.Node): node is ESTree.Node & { readonly declare: true } => 'declare' in node && node.declare;
const isShape = Nodes.is('TSTypeLiteral', 'TSFunctionType', 'TSConstructorType', 'TSUnionType', 'TSIntersectionType', 'TSTupleType', 'TSArrayType', 'TSMappedType', 'TSTemplateLiteralType');

const isShorthand = ({ parent }: ESTree.Node): boolean => {
    const property = parent?.type === 'AssignmentPattern' ? parent.parent : parent;
    return property?.type === 'Property' && property.shorthand;
};

const privateCase = ({ key }: ESTree.AccessorProperty | ESTree.MethodDefinition | ESTree.PropertyDefinition) =>
    key.type === 'PrivateIdentifier' && !VALUES.patterns.some((pattern) => pattern.test(key.name)) ? [{ node: key, messageId: 'cased' as const, data: { name: `#${key.name}`, kind: 'private member', casing: VALUES.casing } }] : [];

const isBindable = (name: string): boolean => isIdentifierName(name) && !isKeyword(name) && !isStrictBindReservedWord(name, true);

const aliased = (node: ESTree.Node, name: string, alias: string, to?: FixFn) => [{ node, messageId: 'aliased' as const, data: { name, alias }, to }];

const replaced = (sourceCode: SourceCode, declaration: ESTree.Node, variable: Variable | undefined, declared: Edit, name: string): FixFn | undefined =>
    variable === undefined || Scopes.reads(variable).some(({ parent }) => parent?.type === 'ExportSpecifier') || declaration.parent?.type === 'ExportNamedDeclaration' || sourceCode.getCommentsInside(declaration).length > 0 ? undefined : () => [declared, ...Edits.rename(variable, name)];

const single = (sourceCode: SourceCode, node: ESTree.VariableDeclarator, name: string): FixFn | undefined => {
    const { parent } = node;
    return parent.type === 'VariableDeclaration' && parent.declarations.length === 1 ? replaced(sourceCode, parent, sourceCode.getDeclaredVariables(node)[0], Edits.remove(sourceCode, parent), name) : undefined;
};

const isShadowed = ({ childScopes }: Scope, name: string): boolean => childScopes.some((child) => child.set.has(name) || isShadowed(child, name));

const canRename = (variable: Variable | undefined, name: string): boolean =>
    variable !== undefined &&
    !Scopes.binds(variable.scope, name) &&
    !isShadowed(variable.scope, name) &&
    !variable.scope.through.some(({ identifier }) => identifier.name === name) &&
    variable.references.every(({ from }) => !Scopes.binds(from, name)) &&
    variable.scope.variables.every(
        ({ identifiers: [declared] }) =>
            declared === undefined ||
            declared.name === name ||
            declared.range[0] >= (variable.identifiers[0]?.range[0] ?? 0) ||
            ((declared.parent.type !== 'ImportSpecifier' || Exports.name(declared.parent.imported) !== name) && [declared.parent, declared.parent.parent].every((holder) => holder?.type !== 'Property' || Nodes.key(holder) !== name)),
    );

const rootName = (name: ESTree.TSTypeName): ESTree.IdentifierReference | undefined => {
    const root = name.type === 'TSQualifiedName' ? rootName(name.left) : name;
    return root?.type === 'Identifier' ? root : undefined;
};

const canRead = (sourceCode: SourceCode, root: ESTree.IdentifierReference, variable: Variable | undefined): boolean => {
    const owner = Scopes.resolve(sourceCode, root);
    return variable?.defs.length === 1 && variable !== owner && variable.references.every(({ from, init }) => init || Scopes.lookup(from, root.name) === owner);
};

const unparenthesized = (type: ESTree.TSType): ESTree.TSType => (type.type === 'TSParenthesizedType' ? unparenthesized(type.typeAnnotation) : type);
const unread = (sourceCode: SourceCode, node: ESTree.Node, kind: 'expression' | 'type' | 'value', isHot = false) => {
    const [variable] = sourceCode.getDeclaredVariables(node);
    const [read, ...rest] = Scopes.reads(variable);
    const isEligible = variable?.defs.length === 1 && read !== undefined && rest.length === 0 && !Nodes.contains(node, read) && !Exports.has(sourceCode, node) && !Exports.memberValues(sourceCode).has(read);
    const isType =
        kind !== 'type' ||
        (isEligible &&
            read.parent?.type === 'TSTypeReference' &&
            read.parent.typeName === read &&
            Scopes.references(sourceCode, node).every(({ resolved, identifier }) => (resolved === null ? !Scopes.binds(sourceCode.getScope(read), identifier.name) : resolved.identifiers.some((declared) => Nodes.contains(node, declared)) || Scopes.lookup(sourceCode.getScope(read), identifier.name) === resolved)));
    const isTable = kind === 'value' && isEligible && Nodes.closest(read, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && TABLE_RUNNERS.has(Nodes.key(ancestor.callee) ?? '') && ancestor.arguments.some((argument) => Nodes.contains(argument, read))) !== undefined;
    const isQueried = kind === 'value' && isEligible && Nodes.closest(read, isQuery) !== undefined;
    const isHotPath = isEligible && isHot && (isQueried || Nodes.closest(read, Nodes.isCallable) !== undefined || Nodes.closest(read, isLoop) !== undefined);
    const literal = node.type === 'VariableDeclarator' && (node.id.typeAnnotation ?? null) === null && (node.init?.type === 'Literal' || (node.init?.type === 'TemplateLiteral' && node.init.expressions.length === 0)) ? node : undefined;
    return isEligible && isType && !isTable && !isHotPath ? [{ node: variable.identifiers[0] ?? node, messageId: 'singleUse' as const, data: { name: variable.name, kind }, to: kind === 'value' && !isQueried && literal !== undefined ? Edits.inline(sourceCode, literal, read) : undefined }] : [];
};

const isDecision = Nodes.is('ArrowFunctionExpression', 'ConditionalExpression', 'FunctionExpression');

const callable = (sourceCode: SourceCode, node: ESTree.Node, held: ESTree.Node | null) => {
    const body = Nodes.isCallable(held) && !held.generator ? Nodes.returned(held) : undefined;
    return body === undefined || Nodes.has(sourceCode, body, { matches: isDecision }) ? [] : unread(sourceCode, node, 'expression');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const declarations = Rule.family(import.meta.url, {
    'binding-case': {
        type: 'suggestion',
        description: 'Report a declared name off the casing its kind takes: PascalCase types, camelCase or PascalCase values, and UPPER_SNAKE_CASE module constants',
        messages: { cased: { fix: '`{{name}}` names a {{kind}}, write it in {{casing}}' } },
        check: {
            Program: (_, { sourceCode }) =>
                sourceCode.scopeManager.scopes
                    .flatMap(({ variables }) => variables)
                    .flatMap((variable) => {
                        const {
                            name,
                            defs: [definition],
                            identifiers: [identifier],
                            references,
                        } = variable;
                        const bare = name.replaceAll(/^_+|(?<!_)_+$/gv, '');
                        const { kind, casing, patterns } = KINDS.find(({ holds }) => holds(variable)) ?? LOCAL;
                        return definition === undefined ||
                            identifier === undefined ||
                            definition.type === 'ImportBinding' ||
                            isShorthand(identifier) ||
                            references.some((reference) => !reference.init && isShorthand(reference.identifier)) ||
                            isAmbient(definition.node) ||
                            Nodes.closest(definition.node, isAmbient) !== undefined ||
                            bare === '' ||
                            name.includes('$') ||
                            patterns.some((pattern) => pattern.test(bare))
                            ? []
                            : [{ variable, definition, identifier, bare, kind, casing }];
                    })
                    .map(({ variable, definition, identifier, bare, kind, casing }) => {
                        const target = variable.name.replace(
                            bare,
                            bare
                                .split('_')
                                .filter((word) => word !== '')
                                .map((word, position) => {
                                    const lower = word === word.toUpperCase() ? word.toLowerCase() : word;
                                    return position === 0 && kind !== 'type' ? lower : `${lower.charAt(0).toUpperCase()}${lower.slice(1)}`;
                                })
                                .join(''),
                        );
                        const isRenamable = !Exports.has(sourceCode, definition.node) && Scopes.reads(variable).every(({ parent }) => parent?.type !== 'ExportSpecifier') && isBindable(target) && canRename(variable, target);
                        return { node: identifier, messageId: 'cased' as const, data: { name: variable.name, kind, casing }, to: isRenamable ? (): Edit[] => [{ range: [identifier.range[0], identifier.range[0] + variable.name.length], text: target }, ...Edits.rename(variable, target)] : undefined };
                    }),
            AccessorProperty: privateCase,
            MethodDefinition: privateCase,
            PropertyDefinition: privateCase,
        },
    },
    'no-aliased-binding': {
        type: 'suggestion',
        description: 'Report a second name bound to an import, export, destructured key, type, or constant',
        messages: { aliased: { fix: '`{{alias}}` is a second name for `{{name}}`, use `{{name}}` itself' }, collision: 'Rename the local declaration of `{{name}}` and import `{{name}}` without `{{alias}}`' },
        check: {
            ImportSpecifier: (node, { sourceCode }) => {
                const name = Exports.name(node.imported);
                const variable = name !== node.local.name && isBindable(name) ? Scopes.declared(sourceCode, node.local) : undefined;
                const colliding = Scopes.definition(variable?.scope.set.get(name));
                const declared = colliding?.parent?.type === 'VariableDeclaration' ? colliding.parent : colliding?.node;
                const local = colliding !== undefined && colliding.type !== 'ImportBinding' && declared !== undefined && (!('declare' in declared) || !declared.declare) && declared.parent?.type !== 'ExportNamedDeclaration' && !Exports.has(sourceCode, colliding.node);
                const messageId = local ? 'collision' : 'aliased';
                return local || canRename(variable, name) ? [{ node, messageId, data: { name, alias: node.local.name }, to: local ? undefined : replaced(sourceCode, node, variable, { range: [node.imported.range[0], node.range[1]], text: name }, name) }] : [];
            },
            TSImportEqualsDeclaration: (node, { sourceCode }) => {
                const { id, moduleReference } = node;
                const target = moduleReference.type === 'TSExternalModuleReference' ? undefined : rootName(moduleReference);
                return target !== undefined && canRead(sourceCode, target, Scopes.declared(sourceCode, id)) ? aliased(node, sourceCode.getText(moduleReference), id.name, replaced(sourceCode, node, Scopes.declared(sourceCode, id), Edits.remove(sourceCode, node), sourceCode.getText(moduleReference))) : [];
            },
            TSTypeAliasDeclaration: (node, { sourceCode }) => {
                const { id, typeAnnotation, typeParameters } = node;
                const type = unparenthesized(typeAnnotation);
                const target = type.type === 'TSTypeReference' ? rootName(type.typeName) : undefined;
                const direct = PRIMITIVES.has(type.type) || (type.type === 'TSImportType' && type.qualifier !== null);
                const parameters = typeParameters?.params ?? [];
                const args = type.type === 'TSTypeReference' || type.type === 'TSImportType' ? (type.typeArguments?.params ?? []) : [];
                const transparent = (target !== undefined || direct) && parameters.map((parameter) => sourceCode.getText(parameter)).join() === args.map((argument) => sourceCode.getText(unparenthesized(argument))).join() && parameters.every(({ name }) => name.name !== target?.name);
                const variable = transparent ? Scopes.lookup(sourceCode.getScope(node), id.name) : undefined;
                const secondName = variable !== undefined && (target === undefined ? variable.defs.length === 1 : canRead(sourceCode, target, variable));
                return secondName ? aliased(node, sourceCode.getText(type), id.name, typeParameters === null ? replaced(sourceCode, node, variable, Edits.remove(sourceCode, node), sourceCode.getText(type)) : undefined) : [];
            },
            ExportSpecifier: (node, { sourceCode }) => {
                const name = Exports.name(node.local);
                const alias = Exports.name(node.exported);
                const reexport = node.parent.type === 'ExportNamedDeclaration' && (node.parent.source !== null || Scopes.definition(Scopes.resolve(sourceCode, node.local))?.type === 'ImportBinding');
                return name !== alias && isBindable(alias) && !reexport ? aliased(node, name, alias) : [];
            },
            'ObjectPattern > Property[shorthand=false]': (node: ESTree.BindingProperty & { readonly parent: ESTree.ObjectPattern }, { sourceCode }) => {
                const name = Nodes.key(node) ?? '';
                const local = node.value.type === 'AssignmentPattern' ? node.value.left : node.value;
                const isRenamed = local.type === 'Identifier' && local.name !== name && isBindable(name) && (!CAMEL.test(local.name) || CAMEL.test(name));
                const variable = isRenamed ? Scopes.declared(sourceCode, local) : undefined;
                const isOmitted = variable?.references.every((reference) => !reference.isRead()) === true && node.parent.properties.at(-1)?.type === 'RestElement';
                const text = node.value.type === 'AssignmentPattern' ? `${name} = ${sourceCode.getText(node.value.right)}` : name;
                return isRenamed && !isOmitted && canRename(variable, name) ? aliased(node, name, local.name, replaced(sourceCode, node, variable, { range: node.range, text }, name)) : [];
            },
            'VariableDeclaration[kind="const"] > VariableDeclarator[init.type="Identifier"]': (node: ESTree.VariableDeclarator & { readonly init: ESTree.IdentifierReference }, { sourceCode }) => {
                const { id, init } = node;
                const variable = Scopes.resolve(sourceCode, init);
                const definition = Scopes.definition(variable);
                const isStable = definition !== undefined && (definition.type !== 'ImportBinding' || definition.node.type === 'ImportNamespaceSpecifier') && Scopes.isFixed(variable);
                const isVisible = sourceCode
                    .getDeclaredVariables(node)
                    .flatMap(Scopes.reads)
                    .every((reader) => Scopes.lookup(sourceCode.getScope(reader), init.name) === variable);
                return id.type === 'Identifier' && (id.typeAnnotation ?? null) === null && isStable && isVisible ? aliased(node, init.name, id.name, single(sourceCode, node, init.name)) : [];
            },
            'VariableDeclaration[kind="const"] > VariableDeclarator[init.type="MemberExpression"]': (node: ESTree.VariableDeclarator & { readonly init: ESTree.MemberExpression }, { sourceCode }) => {
                const { id, init } = node;
                const owner = init.object.type === 'MemberExpression' ? init.object.object : init.object;
                const member = Members.of(sourceCode, init);
                const binding = owner.type === 'Identifier' ? Scopes.resolve(sourceCode, owner) : undefined;
                const reads = sourceCode.getDeclaredVariables(node)[0]?.references.filter((reference) => reference.isRead()) ?? [];
                return id.type === 'Identifier' &&
                    (id.typeAnnotation ?? null) === null &&
                    node.parent.parent?.type !== 'ExportNamedDeclaration' &&
                    member !== undefined &&
                    (member.source === 'effect' || member.source.startsWith('effect/')) &&
                    binding !== undefined &&
                    reads.length > 0 &&
                    reads.every(({ identifier }) => Scopes.lookup(sourceCode.getScope(identifier), binding.name) === binding && identifier.parent.type !== 'ExportSpecifier' && (identifier.parent.type !== 'Property' || !identifier.parent.shorthand))
                    ? aliased(node, sourceCode.getText(init), id.name, single(sourceCode, node, sourceCode.getText(init)))
                    : [];
            },
        },
    },
    'no-packed-binding': {
        type: 'suggestion',
        description: 'Report a literal built only to unpack its fields at once',
        messages: { packed: { suggest: 'The literal only groups {{count}} separate values. Bind them directly while preserving when each expression runs' }, dropped: 'The literal evaluates {{count}} values and binds {{bound}}. Make the discarded evaluations explicit' },
        check: {
            'VariableDeclarator[id.type=/^(Array|Object)Pattern$/u]': (node: ESTree.VariableDeclarator, { sourceCode }) => {
                const { id, init } = node;
                const literal = init?.type === 'TSAsExpression' && Nodes.isConst(init.typeAnnotation) ? init.expression : init;
                const { parent } = node;
                const fields = literal?.type === 'ObjectExpression' && literal.properties.every((property) => property.type === 'Property' && property.kind === 'init' && !property.method) ? literal.properties : [];
                const keys = new Set(fields.map(Nodes.key));
                const isTuple =
                    id.type === 'ArrayPattern' && literal?.type === 'ArrayExpression' && id.elements.length <= literal.elements.length && id.elements.every((element) => element === null || element.type === 'Identifier') && literal.elements.every((element) => element !== null && element.type !== 'SpreadElement');
                const isRecord = id.type === 'ObjectPattern' && keys.size === fields.length && !keys.has(undefined) && !keys.has('__proto__') && id.properties.every((property) => property.type === 'Property' && property.value.type === 'Identifier' && keys.has(Nodes.key(property)));
                const tuple = isTuple ? literal.elements.map((value, position) => [id.elements[position], value] as const) : [];
                const record = isRecord ? fields.map((field) => [id.properties.find((held) => Nodes.key(held) === Nodes.key(field)), field] as const) : [];
                const pairs = [...tuple, ...record].map((pair) => pair.map((side) => (side?.type === 'Property' ? side.value : side)));
                const bound = pairs.filter(([target]) => target !== null && target !== undefined).length;
                const steps = pairs.map((pair) => `const ${pair.map((side) => (side === null || side === undefined ? '' : sourceCode.getText(side))).join(' = ')};`);
                const isStatement = parent.type === 'VariableDeclaration' && parent.kind === 'const' && parent.declarations.length === 1 && (parent.parent.type === 'BlockStatement' || parent.parent.type === 'Program');
                const unpacked =
                    isStatement && (id.type !== 'ObjectPattern' || id.properties.length === bound) && sourceCode.getCommentsInside(parent).length === 0 && sourceCode.getDeclaredVariables(node).every((binding) => Scopes.reads(binding).every(({ range }) => range[0] >= parent.range[1]))
                        ? (fixer: Fixer) => fixer.replaceText(parent, steps.join('\n'))
                        : undefined;
                return bound > 0 && (id.typeAnnotation ?? null) === null ? [{ node, messageId: bound < pairs.length ? 'dropped' : 'packed', data: { bound, count: pairs.length }, to: unpacked }] : [];
            },
        },
    },
    'no-single-use-declaration': {
        type: 'suggestion',
        description: 'Report a module value, function, or type read once, whose body belongs at its reader',
        messages: { singleUse: { fix: '`{{name}}` has one reader, write its {{kind}} there' } },
        check: {
            FunctionDeclaration: (node, { sourceCode }) => callable(sourceCode, node, node),
            'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator, { sourceCode }) => {
                const value = node.init === null ? undefined : Nodes.unwrap(node.init);
                const isPlain = (value?.type === 'Literal' && !('regex' in value) && typeof value.value !== 'number') || (value?.type === 'TemplateLiteral' && value.expressions.length === 0);
                const isConfig =
                    (node.id.typeAnnotation ?? null) === null &&
                    node.init?.type !== 'TSSatisfiesExpression' &&
                    (value?.type === 'ArrayExpression' || value?.type === 'ObjectExpression' || (value?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, value.callee, 'Set')) || (value?.type === 'CallExpression' && Members.is(sourceCode, value.callee, SIMPLE_SCHEMAS)));
                return [...callable(sourceCode, node, node.init), ...(node.parent.parent?.type === 'Program' && (isPlain || isConfig) ? unread(sourceCode, node, 'value', !isPlain) : [])];
            },
            TSTypeAliasDeclaration: (node, { sourceCode }) => {
                const type = node.typeAnnotation;
                const argumentsUsed = type.type === 'TSTypeReference' && type.typeArguments !== null && node.typeParameters === null;
                const projected = type.type === 'TSIndexedAccessType' && (type.indexType.type !== 'TSLiteralType' || !Nodes.isLiteral(type.indexType.literal, 'Type'));
                const keys = type.type === 'TSTypeOperator' && type.operator === 'keyof';
                return !node.declare && (node.parent.type === 'Program' || node.parent.type === 'BlockStatement') && (isShape(type) || argumentsUsed || projected || keys) && (node.typeParameters === null || !Nodes.has(sourceCode, type, { matches: isConditionalType })) ? unread(sourceCode, node, 'type') : [];
            },
            TSInterfaceDeclaration: (node, { sourceCode }) => (!node.declare && (node.parent.type === 'Program' || node.parent.type === 'BlockStatement') && node.extends.length === 0 && !Nodes.has(sourceCode, node.body, { matches: isThis }) ? unread(sourceCode, node, 'type') : []),
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { declarations };
