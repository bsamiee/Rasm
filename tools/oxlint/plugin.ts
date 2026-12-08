import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import { type Definition, definePlugin, defineRule, type ESTree, type Scope, type SourceCode, type Variable } from '@oxlint/plugins';
import { Array, Function, Match, Number, Option, Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameOf = (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name);
const bindable = (name: string) => isIdentifierName(name) && !isKeyword(name) && !isStrictBindReservedWord(name, true);
const isExported = ({ references }: Variable) => references.some(({ identifier }) => ['ExportDefaultDeclaration', 'ExportSpecifier', 'TSExportAssignment'].includes(identifier.parent.type));
const keyOf = Match.type<ESTree.ObjectProperty['key']>().pipe(
    Match.when({ type: 'Identifier' }, ({ name }) => name),
    Match.when({ type: 'Literal', value: Predicate.or(Predicate.isString, Predicate.isNumber) }, ({ value }) => `${value}`),
    Match.option,
);
const keysOf = (holder: ESTree.Node): readonly string[] =>
    Match.value(holder).pipe(
        Match.when({ type: Match.is('TSAsExpression', 'TSSatisfiesExpression') }, ({ expression }) => keysOf(expression)),
        Match.when({ type: 'ObjectExpression' }, ({ properties }) => properties.flatMap((property) => (property.type === 'Property' && !property.computed ? Option.toArray(keyOf(property.key)) : []))),
        Match.when({ type: Match.is('ClassDeclaration', 'ClassExpression') }, ({ body }) => body.body.flatMap((element) => (element.type === 'PropertyDefinition' && element.static && !element.computed ? Option.toArray(keyOf(element.key)) : []))),
        Match.orElse(() => []),
    );
const outer = (node: ESTree.Node): ESTree.Node | null =>
    Match.value(node.parent).pipe(
        Match.when({ type: Match.is('ParenthesizedExpression', 'TSAsExpression', 'TSSatisfiesExpression', 'TSInstantiationExpression', 'TSNonNullExpression', 'TSTypeAssertion') }, outer),
        Match.orElse((parent) => parent),
    );
const branches = (sourceCode: SourceCode, node: ESTree.Node): boolean =>
    Match.value(node).pipe(
        Match.when({ type: Match.is('ConditionalExpression', 'LogicalExpression', 'IfStatement', 'SwitchStatement', 'ForStatement', 'ForInStatement', 'ForOfStatement', 'WhileStatement', 'DoWhileStatement') }, Function.constTrue),
        Match.when({ type: Match.is('FunctionExpression', 'ArrowFunctionExpression', 'FunctionDeclaration') }, Function.constFalse),
        Match.orElse((held) =>
            (sourceCode.visitorKeys[held.type] ?? [])
                .flatMap((key) => (Predicate.hasProperty(held, key) ? Array.ensure(held[key]) : []))
                .filter((child): child is ESTree.Node => Predicate.hasProperty(child, 'type') && Predicate.isString(child.type))
                .some((child) => branches(sourceCode, child)),
        ),
    );
const suite = (callee: ESTree.Node): boolean =>
    Match.value(callee).pipe(
        Match.when({ type: 'Identifier', name: Match.is('describe', 'suite') }, Function.constTrue),
        Match.when({ type: 'MemberExpression' }, ({ object }) => suite(object)),
        Match.when({ type: 'CallExpression' }, (call) => suite(call.callee)),
        Match.orElse(Function.constFalse),
    );
const literal = (node: ESTree.Node | null): boolean =>
    Match.value(node).pipe(
        Match.when({ type: 'Literal' }, ({ value }) => Predicate.isString(value) || Predicate.isNumber(value) || Predicate.isBoolean(value) || Predicate.isBigInt(value)),
        Match.when({ type: 'TemplateLiteral' }, ({ expressions }) => Array.isReadonlyArrayEmpty(expressions)),
        Match.when({ type: 'UnaryExpression', operator: '-', argument: { type: 'Literal', value: Predicate.isNumber } }, Function.constTrue),
        Match.when({ type: 'TSAsExpression', typeAnnotation: { type: 'TSTypeReference', typeName: { type: 'Identifier', name: 'const' } } }, ({ expression }) => literal(expression)),
        Match.orElse(Function.constFalse),
    );
const holderDepth = (sourceCode: SourceCode, node: ESTree.Node): Option.Option<number> =>
    Match.value(node.parent).pipe(
        Match.when({ type: 'Property', value: (value: unknown) => value === node }, (property) => Option.map(holderDepth(sourceCode, property.parent), Number.increment)),
        Match.when({ type: 'PropertyDefinition', static: true, value: (value: unknown) => value === node, parent: { type: 'ClassBody' } }, (definition) => Option.map(holderDepth(sourceCode, definition.parent.parent), Number.increment)),
        Match.when({ type: Match.is('TSAsExpression', 'TSSatisfiesExpression', 'VariableDeclaration') }, (parent) => holderDepth(sourceCode, parent)),
        Match.when({ type: 'VariableDeclarator', init: (init: unknown) => init === node }, (declarator) => holderDepth(sourceCode, declarator.parent)),
        Match.when({ type: 'CallExpression', callee: { type: 'MemberExpression', computed: false, object: { type: 'Identifier', name: 'Object' }, property: { name: 'assign' } }, arguments: (values: readonly unknown[]) => values.includes(node) }, (call) =>
            Option.filter(holderDepth(sourceCode, call), () => sourceCode.isGlobalReference(call.callee.object)),
        ),
        Match.when({ type: Match.is('ExportDefaultDeclaration', 'ExportNamedDeclaration') }, () => Option.some(0)),
        Match.when({ type: 'Program' }, () => Option.liftPredicate(0, () => sourceCode.getDeclaredVariables(node).some(isExported))),
        Match.orElse(() => Option.none()),
    );
const resolve = (sourceCode: SourceCode, node: ESTree.Node) => Option.fromNullishOr(sourceCode.getScope(node).references.find(({ identifier }) => identifier === node)?.resolved);
const imported = (sourceCode: SourceCode, node: ESTree.Node): Option.Option<{ readonly source: string; readonly name: string }> =>
    resolve(sourceCode, node).pipe(
        Option.flatMapNullishOr(({ defs }) => defs[0]),
        Option.flatMap(
            Match.type<Definition>().pipe(
                Match.when({ type: 'ImportBinding', node: { type: 'ImportSpecifier' }, parent: { type: 'ImportDeclaration' } }, (definition) => ({ source: definition.parent.source.value, name: nameOf(definition.node.imported) })),
                Match.option,
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

export default definePlugin({
    meta: { name: 'rasm' },
    rules: {
        'max-params': defineRule({
            meta: { messages: { maxParams: 'Take one record keyed by role in place of {{count}} positional parameters; a signature the repository owns takes three at most.' } },
            create: (context) => ({
                ':matches(FunctionDeclaration, FunctionExpression, ArrowFunctionExpression, TSDeclareFunction, TSEmptyBodyFunctionExpression, TSFunctionType, TSMethodSignature, TSCallSignatureDeclaration)': (node: Extract<ESTree.Node, { readonly params: readonly ESTree.ParamPattern[] }>) => {
                    const holder = Match.value(node.parent).pipe(
                        Match.when({ type: 'Property', parent: { type: 'ObjectExpression' } }, ({ parent }) => parent),
                        Match.orElse(() => node),
                    );
                    const fixed = Match.value({ member: node.parent, call: holder.parent }).pipe(
                        Match.when({ member: { kind: 'constructor' } }, Function.constFalse),
                        Match.when({ member: { override: true } }, Function.constTrue),
                        Match.when({ member: { type: 'TSTypeParameterInstantiation', parent: { type: Match.is('CallExpression', 'NewExpression') } } }, Function.constTrue),
                        Match.when({ member: { type: Match.is('MethodDefinition', 'PropertyDefinition'), static: false, accessibility: Predicate.isNullish, key: { type: 'Identifier' }, parent: { parent: { implements: (list: readonly unknown[] = []) => list.length > 0 } } } }, Function.constTrue),
                        Match.when({ call: { type: Match.is('CallExpression', 'NewExpression'), arguments: (values: readonly unknown[]) => values.includes(holder) } }, () =>
                            node.params.some((param) => param.type !== 'AssignmentPattern' && param.type !== 'TSParameterProperty' && Predicate.isNullish(param.typeAnnotation)),
                        ),
                        Match.orElse(Function.constFalse),
                    );
                    const count = node.params.flatMap((param) =>
                        Match.value(param).pipe(
                            Match.when({ type: 'RestElement', argument: { type: 'ArrayPattern' } }, ({ argument }) => argument.elements),
                            Match.when({ type: 'Identifier', name: 'this' }, Array.empty),
                            Match.orElse(Array.of),
                        ),
                    ).length;
                    Option.liftPredicate(count, (held) => held > 3 && !fixed).pipe(Option.match({ onNone: Function.constVoid, onSome: (held) => context.report({ node, messageId: 'maxParams', data: { count: held } }) }));
                },
            }),
        }),
        'max-nested-callbacks': defineRule({
            meta: { messages: { nestedCallbacks: 'Flatten the {{depth}} callbacks holding this one into one pipe or one generator, three at most.' } },
            create: (context) => ({
                ':matches(FunctionExpression, ArrowFunctionExpression)': (node: ESTree.Function | ESTree.ArrowFunctionExpression) =>
                    Option.liftPredicate(
                        Array.unfold(
                            Option.some(context.sourceCode.getScope(node)),
                            Option.map((scope): readonly [Scope, Option.Option<Scope>] => [scope, Option.fromNullishOr(scope.upper)]),
                        ).filter(
                            ({ type, block }) =>
                                type === 'function' &&
                                Match.value({ block, call: outer(block) }).pipe(
                                    Match.when({ call: { type: 'CallExpression', callee: suite } }, Function.constFalse),
                                    Match.when({ block: { type: 'ArrowFunctionExpression', expression: true }, call: { type: 'CallExpression' } }, ({ block: { body } }) => branches(context.sourceCode, body)),
                                    Match.when({ block: { type: Match.is('FunctionExpression', 'ArrowFunctionExpression'), generator: false }, call: { type: 'CallExpression' } }, Function.constTrue),
                                    Match.when({ block: { type: 'FunctionExpression', generator: true }, call: { type: 'CallExpression' } }, ({ call }) => outer(call)?.type === 'CallExpression'),
                                    Match.orElse(Function.constFalse),
                                ),
                        ),
                        (callbacks) => callbacks.length > 3 && callbacks[0]?.block === node,
                    ).pipe(Option.match({ onNone: Function.constVoid, onSome: ({ length }) => context.report({ node, messageId: 'nestedCallbacks', data: { depth: length - 1 } }) })),
            }),
        }),
        'no-aliased-binding': defineRule({
            meta: {
                messages: {
                    aliasedImport: 'Avoid renaming `{{imported}}` to `{{local}}`; import the original name directly.',
                    aliasedExport: 'Avoid renaming `{{local}}` to `{{exported}}` on export; declare the symbol with its exported name directly.',
                    aliasedField: 'Avoid renaming field `{{key}}` to `{{local}}`; bind it as `{{key}}`, or read it from its object.',
                    discardedField: 'Drop `{{key}}` through `Struct.omit` in place of binding it to an unread `{{local}}` beside a rest element.',
                },
            },
            create: (context) => ({
                ImportDeclaration: ({ specifiers }) =>
                    specifiers
                        .filter((node): node is ESTree.ImportSpecifier => node.type === 'ImportSpecifier' && bindable(nameOf(node.imported)) && nameOf(node.imported) !== node.local.name)
                        .forEach((node) => context.report({ node, messageId: 'aliasedImport', data: { imported: nameOf(node.imported), local: node.local.name } })),
                ExportNamedDeclaration: ({ specifiers }) => specifiers.filter(({ local, exported }) => bindable(nameOf(exported)) && nameOf(local) !== nameOf(exported)).forEach((node) => context.report({ node, messageId: 'aliasedExport', data: { local: nameOf(node.local), exported: nameOf(node.exported) } })),
                'ObjectPattern > Property[computed=false][shorthand=false]': (node: (ESTree.BindingProperty | ESTree.AssignmentTargetPropertyProperty) & { readonly parent: ESTree.ObjectPattern }) =>
                    Option.all({
                        key: Option.filter(keyOf(node.key), bindable),
                        local: Match.value(node.value).pipe(
                            Match.when({ type: 'Identifier' }, ({ name }) => name),
                            Match.when({ type: 'AssignmentPattern', left: { type: 'Identifier' } }, ({ left }) => left.name),
                            Match.option,
                        ),
                    }).pipe(
                        Option.filter(({ key, local }) => local !== key),
                        Option.let('scope', () => context.sourceCode.getScope(node)),
                        Option.let('discarded', ({ local, scope }) => node.parent.properties.some(({ type }) => type === 'RestElement') && Option.exists(Option.fromNullishOr(scope.set.get(local)), ({ references }) => references.every((reference) => !reference.isRead()))),
                        Option.filter(
                            ({ key, local, scope, discarded }) =>
                                discarded ||
                                (!(/^[a-z][a-zA-Z\d]*$/u.test(local) && !/^[a-z][a-zA-Z\d]*$/u.test(key)) &&
                                    !scope.through.some(({ identifier }) => identifier.name === key) &&
                                    !context.sourceCode.scopeManager.scopes.some(
                                        (held) =>
                                            held.block.range[0] <= node.range[0] &&
                                            node.range[1] <= held.block.range[1] &&
                                            (held.set.get(key)?.defs ?? []).some(
                                                ({ type, name, node: declared, parent }) =>
                                                    (held === scope || type === 'FunctionName' || name.range[1] <= node.range[0]) &&
                                                    !['TSTypeAliasDeclaration', 'TSInterfaceDeclaration', 'TSTypeParameter'].includes(declared.type) &&
                                                    !(declared.type === 'ImportSpecifier' && declared.importKind === 'type') &&
                                                    !(parent?.type === 'ImportDeclaration' && parent.importKind === 'type'),
                                            ),
                                    )),
                        ),
                        Option.match({ onNone: Function.constVoid, onSome: ({ key, local, discarded }) => context.report({ node, messageId: discarded ? 'discardedField' : 'aliasedField', data: { key, local } }) }),
                    ),
            }),
        }),
        'no-eval-worker': defineRule({
            meta: { messages: { noEvalWorker: 'Avoid `new Worker(..., { eval: true })`; pass a dedicated worker module file or use `effect/workers`.' } },
            create: (context) => ({
                "NewExpression:matches([callee.name='Worker'], [callee.computed=false][callee.property.name='Worker']) > ObjectExpression.arguments:nth-child(2) > Property:not([computed=true], [value.raw='false']):matches([key.name='eval'], [key.value='eval'])": (node) =>
                    context.report({ node, messageId: 'noEvalWorker' }),
            }),
        }),
        'no-forwarded-member': defineRule({
            meta: {
                messages: {
                    renamed: 'Declare `{{key}}` in place, or name its declaration `{{key}}`, in place of exporting `{{value}}` under a second name.',
                    reexported: 'Import `{{value}}` from its own module where it is read, in place of re-exporting it as `{{key}}`.',
                    forwarded: 'Read `{{value}}` from its owner, in place of forwarding it as `{{key}}`.',
                },
            },
            create: (context) => {
                const bound = new Set(context.sourceCode.scopeManager.scopes.flatMap(({ type, variables }) => variables.filter(({ defs }) => type === 'global' || (type === 'module' && defs.some((definition) => definition.type === 'ImportBinding'))).map(({ name }) => name)));
                const report = (node: ESTree.ObjectProperty | ESTree.PropertyDefinition) =>
                    Option.all({
                        key: Option.filter(keyOf(node.key), isIdentifierName),
                        value: Option.fromNullishOr(node.value),
                        holder: Option.filter(
                            Option.fromNullishOr(node.type === 'Property' ? node.parent : node.parent.parent),
                            (holder) =>
                                !keysOf(holder).some(Predicate.not(isIdentifierName)) &&
                                !Match.value(outer(holder)).pipe(
                                    Match.when({ type: 'VariableDeclarator' }, (declarator) =>
                                        context.sourceCode
                                            .getDeclaredVariables(declarator)
                                            .flatMap(({ references }) => references)
                                            .some(({ identifier }) => identifier.parent.type === 'SpreadElement' || (identifier.parent.type === 'CallExpression' && identifier.parent.callee !== identifier)),
                                    ),
                                    Match.orElse(Function.constFalse),
                                ),
                        ),
                    }).pipe(
                        Option.bind('level', ({ holder }) => holderDepth(context.sourceCode, holder)),
                        Option.bind('root', ({ value }) =>
                            Option.fromNullishOr(context.sourceCode.getScope(value).references.find(({ identifier }) => identifier.range[0] === value.range[0])?.resolved).pipe(
                                Option.filter(({ scope, defs }) => defs.length > 0 && ['module', 'global'].includes(scope.type) && context.sourceCode.getTokens(value).every((token) => token.type !== 'Punctuator' || token.value === '.')),
                            ),
                        ),
                        Option.bind('messageId', ({ key, value, level, root }) =>
                            Match.value({ type: value.type, named: value.type === 'Identifier' && value.name === key, imported: root.defs.some(({ type }) => type === 'ImportBinding'), last: value.type === 'MemberExpression' && !value.computed && value.property.name === key }).pipe(
                                Match.when({ type: 'Identifier', imported: true, named: false }, () => Option.some('reexported')),
                                Match.when({ type: 'Identifier', imported: true }, () => Option.liftPredicate('reexported', () => node.type !== 'Property' || node.shorthand)),
                                Match.when({ type: 'Identifier', named: false }, () => Option.liftPredicate('renamed', () => !bound.has(key))),
                                Match.when({ type: 'MemberExpression', last: true }, () => Option.liftPredicate('forwarded', () => level === 0)),
                                Match.orElse(() => Option.none()),
                            ),
                        ),
                        Option.filter(({ messageId, key, holder }) =>
                            Match.value(outer(holder))
                                .pipe(
                                    Match.when({ type: 'Property', parent: { type: 'ObjectExpression' } }, (held) => held.parent.properties.flatMap((property) => (property !== held && property.type === 'Property' ? [property.value] : []))),
                                    Match.when({ type: Match.is('Program', 'ExportNamedDeclaration') }, () =>
                                        context.sourceCode.ast.body.flatMap((statement) => (statement.type === 'ExportNamedDeclaration' ? Option.toArray(Option.fromNullishOr(statement.declaration)) : [statement])).filter((statement) => statement.type === 'ClassDeclaration' && statement !== holder),
                                    ),
                                    Match.orElse(() => []),
                                )
                                .every((sibling) => messageId === 'forwarded' || !keysOf(sibling).includes(key)),
                        ),
                        Option.match({ onNone: Function.constVoid, onSome: ({ messageId, key, value }) => context.report({ node, messageId, data: { key, value: context.sourceCode.getText(value) } }) }),
                    );
                return {
                    'ObjectExpression > Property[kind="init"][method=false][computed=false]': report,
                    'ClassBody > PropertyDefinition[static=true][computed=false]': report,
                };
            },
        }),
        'no-imperative': defineRule({
            meta: {
                messages: {
                    binding: 'Bind each value with `const` from one expression; state threaded across statements becomes a fold, `Array.mapAccum`, or a `Ref`.',
                    loop: 'Replace the loop with a traversal: an `Array` or `Iterator` member, `Array.mapAccum`, `Effect.forEach`, or a `Stream`.',
                    branch: 'Replace the `else` branch with an expression: a `Match` or union fold, an `Option` or `Result` combinator, or a record keyed by case.',
                },
            },
            create: (context) => ({
                'VariableDeclaration[kind="let"]': (node) => context.report({ node, messageId: 'binding' }),
                ':matches(ForStatement, ForInStatement, ForOfStatement, WhileStatement, DoWhileStatement)': (node) => context.report({ node, messageId: 'loop' }),
                'IfStatement > .alternate': (node) => context.report({ node, messageId: 'branch' }),
            }),
        }),
        'no-readonly-type-literal-wrapper': defineRule({
            meta: { fixable: 'code', messages: { redundantWrapper: 'Write readonly property modifiers directly on the object type literal instead of wrapping it in Readonly<{ ... }>.' } },
            create: (context) => ({
                'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1] > TSTypeParameterInstantiation > TSTypeLiteral': (node: ESTree.TSTypeLiteral & { readonly parent: { readonly parent: ESTree.TSTypeReference } }) =>
                    context.report({
                        node: node.parent.parent,
                        messageId: 'redundantWrapper',
                        fix: (fixer) =>
                            node.members.some(({ type }) => type === 'TSMethodSignature')
                                ? []
                                : [
                                      fixer.removeRange([node.parent.parent.range[0], node.range[0]]),
                                      ...node.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')),
                                      fixer.removeRange([node.range[1], node.parent.parent.range[1]]),
                                  ],
                    }),
            }),
        }),
        'no-single-use-declaration': defineRule({
            meta: {
                messages: {
                    singleUse: '`{{name}}` is read once; move its body, type, or value into its reader.',
                    hoisted: '`{{name}}` reads nothing its enclosing function binds; declare it once at module scope.',
                },
            },
            create: (context) => {
                const callable = (node: ESTree.Node | null): boolean =>
                    Match.value(node).pipe(
                        Match.when({ type: Match.is('ArrowFunctionExpression', 'FunctionExpression', 'FunctionDeclaration'), typeParameters: Predicate.isNullish }, Function.constTrue),
                        Match.when({ type: 'CallExpression', arguments: [{ type: 'FunctionExpression' }] }, ({ callee, arguments: [generator] }) =>
                            Match.value(callee.type === 'CallExpression' ? callee.callee : callee).pipe(
                                Match.when({ type: 'MemberExpression', computed: false }, ({ object, property }) => callable(generator) && ['fn', 'fnUntraced'].includes(property.name) && Option.exists(imported(context.sourceCode, object), ({ source, name }) => source === 'effect' && name === 'Effect')),
                                Match.orElse(Function.constFalse),
                            ),
                        ),
                        Match.orElse(Function.constFalse),
                    );
                const report = (node: ESTree.Node, held: ESTree.Node | null, single: (scope: Scope, read: ESTree.Node) => boolean) => {
                    const free = Option.fromNullishOr(held).pipe(
                        Option.flatMapNullishOr((fn) => context.sourceCode.scopeManager.acquire(fn)),
                        Option.exists(
                            ({ type, block, through }) =>
                                type === 'function' &&
                                through.every(({ resolved }) => resolved === null || ['module', 'global'].includes(resolved.scope.type) || resolved.defs.some((definition) => definition.node === node)) &&
                                !context.sourceCode.getTokens(block).some((token) => token.type === 'PrivateIdentifier' || (block.type === 'ArrowFunctionExpression' && ['this', 'super'].includes(token.value))),
                        ),
                    );
                    context.sourceCode
                        .getDeclaredVariables(node)
                        .filter((variable) => variable.defs.length === 1 && variable.defs.every(({ type }) => type !== 'Parameter') && !isExported(variable))
                        .forEach((variable) =>
                            Array.matchLeft(
                                variable.references.filter(({ init }) => !init),
                                {
                                    onEmpty: () => Option.none<string>(),
                                    onNonEmpty: ({ identifier }, rest) =>
                                        Option.liftPredicate('singleUse', () => single(variable.scope, identifier) && Array.isReadonlyArrayEmpty(rest) && (identifier.range[0] < node.range[0] || identifier.range[0] >= node.range[1]) && Option.isNone(holderDepth(context.sourceCode, identifier))).pipe(
                                            Option.orElse(() => Option.liftPredicate('hoisted', () => free && variable.scope.type !== 'module')),
                                        ),
                                },
                            ).pipe(Option.match({ onNone: Function.constVoid, onSome: (messageId) => context.report({ node: variable.identifiers[0] ?? node, messageId, data: { name: variable.name } }) })),
                        );
                };
                return {
                    ':not(ExportNamedDeclaration, ExportDefaultDeclaration) > FunctionDeclaration': (node: ESTree.Function) => report(node, node, () => callable(node)),
                    'Program > TSTypeAliasDeclaration': (node: ESTree.TSTypeAliasDeclaration) =>
                        report(
                            node,
                            null,
                            (scope, read) =>
                                scope.type === 'module' &&
                                !Array.zip(node.typeParameters?.params ?? [], read.parent?.type === 'TSTypeReference' ? (read.parent.typeArguments?.params ?? []) : []).some(
                                    ([{ name, constraint }, argument]) =>
                                        (context.sourceCode.scopeManager.acquire(node)?.set.get(name.name)?.references ?? []).some(
                                            ({ identifier: { parent } }) => (parent === node.typeAnnotation && constraint !== null) || (parent.parent?.type === 'TSConditionalType' && parent.parent.checkType === parent) || (parent.parent?.type === 'TSTypeOperator' && parent.parent.parent.type === 'TSMappedType'),
                                        ) && !(argument.type === 'TSTypeReference' && Option.exists(resolve(context.sourceCode, argument.typeName), ({ identifiers }) => identifiers[0]?.parent.type === 'TSTypeParameter')),
                                ),
                        ),
                    'Program > TSInterfaceDeclaration': (node: ESTree.TSInterfaceDeclaration) => report(node, null, (scope) => scope.type === 'module' && !context.sourceCode.getTokens(node.body).some(({ value }) => value === 'this')),
                    ':not(ExportNamedDeclaration) > VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator) => report(node, node.init, (scope) => callable(node.init) || (literal(node.init) && scope.type === 'module')),
                };
            },
        }),
        'no-trivial-const-alias': defineRule({
            meta: { messages: { trivialAlias: 'Avoid trivial alias `const {{alias}} = {{target}}`; reference `{{target}}` directly.' } },
            create: (context) => ({
                'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"][init.type="Identifier"]:not([id.typeAnnotation], [init.name=/^(?:Infinity|NaN|undefined)$/])': (declarator: ESTree.VariableDeclarator) =>
                    context.sourceCode
                        .getScope(declarator)
                        .references.filter(({ identifier, resolved }) => identifier === declarator.init && (resolved?.references.every((reference) => reference.init || !reference.isWrite()) ?? true))
                        .forEach(({ identifier }) => context.report({ node: declarator, messageId: 'trivialAlias', data: { alias: context.sourceCode.getText(declarator.id), target: context.sourceCode.getText(identifier) } })),
            }),
        }),
        'prefer-schema-opaque': defineRule({
            meta: { messages: { preferOpaque: 'Declare `{{name}}` as a `Schema.Opaque` class instead of pairing its struct schema with `typeof {{name}}.Type` or a duplicate interface.' } },
            create: (context) => {
                const steps = ['annotate', 'brand', 'check', 'encodeKeys', 'mapFields'];
                const fromSchema = (node: ESTree.Node, members: readonly string[]) =>
                    Option.exists(imported(context.sourceCode, node), ({ source, name }) => source === 'effect/Schema' && members.includes(name)) ||
                    (node.type === 'MemberExpression' && !node.computed && members.includes(node.property.name) && Option.exists(imported(context.sourceCode, node.object), ({ source, name }) => source === 'effect' && name === 'Schema'));
                const isStep = (node: ESTree.Node): boolean => node.type === 'CallExpression' && fromSchema(node.callee, steps);
                const isStruct = (node: ESTree.Node): boolean =>
                    node.type === 'CallExpression' &&
                    (fromSchema(node.callee, ['Struct', 'TaggedStruct', 'StructWithRest']) ||
                        (Option.exists(imported(context.sourceCode, node.callee), ({ source, name }) => ['effect', 'effect/Function'].includes(source) && name === 'pipe') && Array.matchLeft(node.arguments, { onEmpty: Function.constFalse, onNonEmpty: (schema, rest) => isStruct(schema) && rest.every(isStep) })) ||
                        (node.callee.type === 'MemberExpression' && !node.callee.computed && [...steps, 'pipe'].includes(node.callee.property.name) && isStruct(node.callee.object) && (node.callee.property.name !== 'pipe' || node.arguments.every(isStep))));
                const isPlain = (node: ESTree.Node | null) => node !== null && isStruct(node) && !Array.window(context.sourceCode.getTokens(node), 2).some(([token, next]) => token.value === 'suspend' && ['(', '<'].includes(next.value));
                const structs = new Set(
                    (context.sourceCode.scopeManager.acquire(context.sourceCode.ast, true)?.variables ?? []).flatMap(({ name, defs: [definition] }) =>
                        Match.value(definition).pipe(
                            Match.when({ node: { type: 'VariableDeclarator', init: isPlain } }, () => [name]),
                            Match.when({ node: { type: 'ClassDeclaration' } }, ({ node: { body } }) => body.body.flatMap((element) => (element.type === 'PropertyDefinition' && element.static && !element.computed && element.key.type === 'Identifier' && isPlain(element.value) ? [`${name}.${element.key.name}`] : []))),
                            Match.orElse(() => []),
                        ),
                    ),
                );
                const report = (node: ESTree.Node, name: string) => Option.liftPredicate(name, (held) => structs.has(held)).pipe(Option.match({ onNone: Function.constVoid, onSome: () => context.report({ node, messageId: 'preferOpaque', data: { name } }) }));
                return {
                    'TSTypeQuery:not(TSTypeAliasDeclaration > TSUnionType > TSTypeQuery) > TSQualifiedName.exprName[right.name="Type"]': (node: ESTree.TSQualifiedName) => report(node.parent, context.sourceCode.getText(node.left)),
                    ':matches(Program, ExportNamedDeclaration) > TSInterfaceDeclaration': ({ id }: ESTree.TSInterfaceDeclaration) => report(id, id.name),
                };
            },
        }),
        'single-export': defineRule({
            meta: { messages: { multipleExports: 'Export at most one concept per module (`{{first}}` is already exported; fold `{{name}}` under `{{first}}` or split into its own module).' } },
            create: (context) => {
                const schemaRooted = (node: ESTree.Node | null): boolean =>
                    Match.value(node).pipe(
                        Match.when({ type: 'CallExpression' }, ({ callee }) => schemaRooted(callee)),
                        Match.when({ type: 'MemberExpression', computed: false, property: { type: 'Identifier', name: Match.is('Class', 'TaggedClass', 'Opaque') } }, ({ object }) => Option.exists(imported(context.sourceCode, object), ({ source, name }) => source === 'effect' && name === 'Schema')),
                        Match.orElse(Function.constFalse),
                    );
                return {
                    Program: ({ body }) => {
                        const exported = Array.dedupeWith(
                            body.flatMap(
                                Match.type<ESTree.Program['body'][number]>().pipe(
                                    Match.when({ type: 'ExportDefaultDeclaration' }, (node): readonly { readonly name: string; readonly node: ESTree.Node; readonly declared: Option.Option<ESTree.Node> }[] => [{ name: 'default', node, declared: Option.some(node.declaration) }]),
                                    Match.when({ type: 'ExportNamedDeclaration' }, (node) => [
                                        ...node.specifiers.map((specifier) => ({ name: nameOf(specifier.exported), node: specifier, declared: resolve(context.sourceCode, specifier.local).pipe(Option.flatMapNullishOr(({ defs }) => defs[0]?.node)) })),
                                        ...Option.toArray(Option.fromNullishOr(node.declaration)).flatMap((declaration) =>
                                            context.sourceCode
                                                .getDeclaredVariables(declaration)
                                                .filter(({ scope }) => scope === context.sourceCode.getScope(node))
                                                .flatMap(({ identifiers }) => identifiers)
                                                .map((identifier) => ({ name: identifier.name, node: identifier, declared: Option.some<ESTree.Node>(declaration) })),
                                        ),
                                    ]),
                                    Match.orElse(() => []),
                                ),
                            ),
                            (left, right) => left.name === right.name,
                        );
                        Array.matchLeft(exported.every(({ declared }) => Option.exists(declared, (node) => node.type === 'ClassDeclaration' && schemaRooted(node.superClass))) ? [] : exported, {
                            onEmpty: Function.constVoid,
                            onNonEmpty: (first, rest) => rest.forEach(({ name, node }) => context.report({ node, messageId: 'multipleExports', data: { first: first.name, name } })),
                        });
                    },
                };
            },
        }),
    },
});
