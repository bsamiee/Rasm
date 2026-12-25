import { isBuiltin } from 'node:module';
import type { Definition, ESTree, Reference, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { type Callable, Nodes, type Site } from '#/ast/nodes';

// --- [VALUES] --------------------------------------------------------------------------

const FAMILY = /^(?:effect|@effect\/[^\/]+)(?:\/|$)/v;
const MODULE = /^[A-Z]/v;
const HOSTS = new Set(['globalThis', 'self', 'window']);
const ARRAY_COPIES = new Set(['concat', 'filter', 'flat', 'flatMap', 'map', 'slice', 'toReversed', 'toSorted', 'toSpliced', 'with']);
const ARRAY_BUILDERS = [['empty', 'make'], ['copy', 'getSomes', 'reverse'], ['filter', 'filterMap', 'flatMap', 'makeBy', 'map', 'range', 'sort'], ['sortWith']];
const TIMEOUTS = new Set(['timeout', 'timeoutOption', 'timeoutOrElse']);
const RUNNERS = { Effect: /^run(?:Callback|Fork|(?:Promise|Sync)(?:Exit)?)(?:With)?$/v };
const RACES = { Effect: ['race', 'raceFirst'] };
const FAILS = { Effect: ['die', 'fail', 'failCause', 'interrupt'] };
const COMPOSES_EFFECT = new Set(['andThen', 'as', 'asVoid', 'catch', 'catchCause', 'catchTag', 'ensuring', 'flatMap', 'map', 'mapBoth', 'mapError', 'onExit', 'provide', 'scoped', 'tap', 'tapError', 'withSpan']);

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly module: string; readonly name: string; readonly source: string };
type Selector = Readonly<Record<string, readonly string[] | RegExp>>;
type Import = { readonly declaration: ESTree.ImportDeclaration; readonly module: string; readonly name: string | undefined; readonly source: string; readonly specifier: ESTree.Node; readonly typeOnly: boolean; readonly variable: Variable };
type Named = { readonly node: ESTree.Node; readonly name: string };
type Method = ESTree.CallExpression & { readonly callee: ESTree.MemberExpression };
type Static = { readonly value: string | number | bigint | boolean | null | undefined };
type Step = { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject?: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] };

class Program {
    static readonly #held = new WeakMap<SourceCode['ast'], Program>();
    static readonly of = (source: SourceCode): Program => Program.#held.getOrInsertComputed(source.ast, () => new Program(source));

    readonly source: SourceCode;
    #references?: ReadonlyMap<ESTree.Node, Reference>;
    #variables?: ReadonlyMap<ESTree.Node, Variable>;
    #imports?: readonly Import[];
    #members?: { readonly nodes: ReadonlyMap<ESTree.Node, Member>; readonly modules: ReadonlyMap<string, readonly (readonly [ESTree.Node, Member])[]> };

    constructor(source: SourceCode) {
        this.source = source;
    }

    text(node: ESTree.Node): string {
        return this.source.getText(node);
    }

    // --- [NAMES]

    get #referenced(): ReadonlyMap<ESTree.Node, Reference> {
        this.#references ??= new Map(this.source.scopeManager.scopes.flatMap(({ references }) => references.map((reference) => [reference.identifier, reference])));
        return this.#references;
    }

    get #named(): ReadonlyMap<ESTree.Node, Variable> {
        this.#variables ??= new Map([
            ...this.source.scopeManager.scopes.flatMap(({ variables }) => variables.flatMap((variable) => variable.identifiers.map((identifier) => [identifier, variable] as const))),
            ...this.#referenced.values().flatMap(({ identifier, resolved }) => (resolved === null ? [] : [[identifier, resolved] as const])),
        ]);
        return this.#variables;
    }

    variable(held: Site | Variable): Variable | undefined {
        return held === null || held === undefined || 'defs' in held ? (held ?? undefined) : this.#named.get(held);
    }

    definition(held: Site | Variable): Definition | undefined {
        const defs = this.variable(held)?.defs;
        return defs?.find(({ node }) => node.type !== 'TSTypeAliasDeclaration' && node.type !== 'TSInterfaceDeclaration') ?? defs?.[0];
    }

    parameter(node: Site | Variable): { readonly callable: Callable; readonly position: number } | undefined {
        const definition = this.definition(node);
        return definition?.type === 'Parameter' && Nodes.isCallable(definition.node) ? { callable: definition.node, position: definition.node.params.indexOf(definition.name) } : undefined;
    }

    callable(node: Site): Callable | undefined {
        const origin = this.origin(node);
        const { type, node: declared } = this.definition(origin) ?? {};
        const held = type === 'FunctionName' && this.isFixed(origin) ? declared : origin;
        return Nodes.isCallable(held) ? held : undefined;
    }

    lookup(from: ESTree.Node | Scope | null, name: string): Variable | undefined {
        const scope = from === null || 'through' in from ? from : this.source.getScope(from);
        return scope === null ? undefined : (scope.set.get(name) ?? this.lookup(scope.upper, name));
    }

    binds(from: ESTree.Node | Scope, name: string): boolean {
        return (this.lookup(from, name)?.defs.length ?? 0) > 0;
    }

    reads(held: Site | Variable): readonly ESTree.Node[] {
        return (this.variable(held)?.references ?? []).filter(({ init }) => !init).map(({ identifier }) => identifier);
    }

    isFixed(held: Site | Variable): boolean {
        return this.variable(held)?.references.every((reference) => reference.init || !reference.isWrite()) === true;
    }

    isGlobal(node: Site, ...names: readonly string[]): boolean {
        const isNamed = (identifier: Site, globals: readonly string[]): boolean => identifier?.type === 'Identifier' && globals.includes(identifier.name) && (this.variable(identifier)?.defs.length ?? 0) === 0;
        return isNamed(node, names) || (node?.type === 'MemberExpression' && names.includes(Nodes.key(node) ?? '') && isNamed(node.object, [...HOSTS]));
    }

    globals(names: ReadonlySet<string>): readonly Named[] {
        const reached = (host: ESTree.Node): readonly Named[] =>
            this.uses(host)
                .map((use) => Nodes.access(use))
                .flatMap(({ member, name }) => (member === undefined ? [] : named(member, name)));
        const named = (node: ESTree.Node, name: string): readonly Named[] => (names.has(name) || !HOSTS.has(name) ? [{ node, name }].filter(() => names.has(name)) : reached(node));
        return this.#referenced
            .values()
            .filter(({ resolved }) => (resolved?.defs.length ?? 0) === 0)
            .flatMap(({ identifier }) => named(identifier, identifier.name))
            .toArray();
    }

    methods(...names: readonly string[]): readonly Method[] {
        const isMethod = (call: ESTree.CallExpression | undefined): call is Method => call?.callee.type === 'MemberExpression' && names.includes(this.key(call.callee) ?? '');
        return this.source.text
            .matchAll(new RegExp(String.raw`\b(?:${names.join('|')})\b|\](?=\s*\()`, 'gv'))
            .map(({ index }) => this.source.getNodeByRangeIndex(index))
            .flatMap((node) => [Nodes.call(Nodes.as(node, 'MemberExpression') ?? Nodes.owner(node, 'MemberExpression', 'property'))].filter(isMethod))
            .toArray();
    }

    references(within: ESTree.Node): readonly Reference[] {
        return this.#referenced
            .values()
            .filter(({ identifier }) => Nodes.contains(within, identifier))
            .toArray();
    }

    fits(node: ESTree.Node, site: ESTree.Node): boolean {
        return this.references(node).every(({ identifier, resolved }) => {
            const held = this.lookup(site, identifier.name);
            return held === (resolved ?? undefined) || (held?.defs.length ?? 0) + (resolved?.defs.length ?? 0) === 0 || resolved?.identifiers.some((declared) => Nodes.contains(node, declared)) === true;
        });
    }

    isClosed(node: ESTree.Node): boolean {
        return !this.isSuspended(node) && this.references(node).every(({ resolved }) => resolved === null || Program.isModuleLevel(resolved) || resolved.identifiers.every((identifier) => Nodes.contains(node, identifier)));
    }

    isUnread(callable: Callable): boolean {
        return this.source
            .getDeclaredVariables(callable)
            .filter(({ defs }) => defs.some(({ type }) => type === 'Parameter'))
            .every(({ references }) => references.every((reference) => !reference.isRead()));
    }

    static isModuleLevel({ scope }: Variable): boolean {
        return scope.type === 'module' || scope.type === 'global';
    }

    // --- [VALUES]

    initializer(node: ESTree.Node): ESTree.Node | undefined {
        const held = Nodes.constant(this.definition(node)?.node);
        return held?.id.type === 'Identifier' ? (held.init ?? undefined) : undefined;
    }

    bound(init: Site): Variable | undefined {
        const declarator = Nodes.owner(init, 'VariableDeclarator', 'init');
        return Nodes.constant(declarator)?.id.type === 'Identifier' ? this.variable(declarator?.id) : undefined;
    }

    origin(node: Site, mode: 'value' | 'unescaped' = 'value'): ESTree.Node | undefined {
        return Nodes.acyclic<ESTree.Node | undefined>(undefined, (given, again) => {
            const held = Nodes.unwrap(given);
            const initializer = mode === 'unescaped' && this.reads(held).some((read) => read !== held) ? undefined : this.initializer(held);
            return initializer === undefined ? held : again(initializer);
        })(node);
    }

    literal<const T extends 'ArrayExpression' | 'ObjectExpression'>(node: Site, type: T): (ESTree.Node & { readonly type: T }) | undefined {
        return Nodes.as(this.origin(node, 'unescaped'), type);
    }

    uses(node: ESTree.Node): readonly ESTree.Node[] {
        const wrapper = Nodes.as(node.parent, 'TSAsExpression', 'TSSatisfiesExpression', 'TSNonNullExpression', 'TSInstantiationExpression');
        const declarator = Nodes.owner(node, 'VariableDeclarator', 'init');
        const isAlias = declarator?.id.type === 'Identifier' && declarator.parent.type === 'VariableDeclaration' && (declarator.parent.kind === 'const' || declarator.parent.kind === 'let');
        const variable = isAlias ? this.variable(declarator.id) : Nodes.as(node, 'FunctionDeclaration')?.id;
        return [node, ...(wrapper?.expression === node ? this.uses(wrapper) : []), ...(this.isFixed(variable) ? this.reads(variable).flatMap((read) => this.uses(read)) : [])];
    }

    value(node: Site): Static | undefined {
        return Nodes.acyclic<Static | undefined>(undefined, (given, again) => {
            const held = Nodes.unwrap(given);
            const known = Nodes.match<Static | undefined>(held, {
                Literal: (literal) => ('regex' in literal ? undefined : { value: literal.value }),
                TemplateLiteral: ({ expressions, quasis: [only] }) => (expressions.length === 0 && typeof only?.value.cooked === 'string' ? { value: only.value.cooked } : undefined),
                UnaryExpression: ({ operator, argument }) => UNARY[operator]?.(again(argument)),
                Identifier: (name) => again(this.initializer(name)),
            });
            const isInfinite = this.isGlobal(held, 'Infinity') || (Nodes.key(held) === 'POSITIVE_INFINITY' && held.type === 'MemberExpression' && this.isGlobal(held.object, 'Number'));
            const constant = isInfinite ? { value: Infinity } : undefined;
            return known ?? (this.isGlobal(held, 'undefined') ? { value: undefined } : constant);
        })(node);
    }

    key(node: ESTree.Node): string | undefined {
        const keyed = Nodes.as(node, 'MemberExpression', 'MethodDefinition', 'Property', 'PropertyDefinition');
        const value = keyed?.computed === true ? this.value(keyed.type === 'MemberExpression' ? keyed.property : keyed.key) : undefined;
        return Nodes.key(node) ?? (value === undefined ? undefined : String(value.value));
    }

    same(left: ESTree.Node, right: ESTree.Node): boolean {
        const value = this.value(left);
        const other = value === undefined ? undefined : this.value(right);
        return this.equal(left, right) || (value !== undefined && other !== undefined && Object.is(value.value, other.value));
    }

    property(node: Site, name: string): ESTree.Node | null | undefined {
        const read = Nodes.acyclic<ESTree.Node | null | undefined>(undefined, (held, again) => {
            const fields = this.literal(held, 'ObjectExpression')?.properties;
            const isAbsent = fields !== undefined || this.value(held) !== undefined;
            return (fields ?? []).reduceRight<ESTree.Node | null | undefined>(
                (later, field) => {
                    const key = Nodes.key(field);
                    const own = key === name && field.type === 'Property' && field.kind === 'init' ? field.value : undefined;
                    const earlier = field.type === 'SpreadElement' ? again(field.argument) : own;
                    return later === null && (key === undefined || key === name || Nodes.isPrototype(field)) ? earlier : later;
                },
                isAbsent ? null : undefined,
            );
        });
        return node === null || node === undefined ? null : read(node);
    }

    option(node: Site, name: string): Static | undefined {
        const property = this.property(node, name);
        return property === null ? { value: undefined } : this.value(property);
    }

    isOption(node: Site, name: string, values: readonly Static['value'][]): boolean {
        const known = this.option(node, name);
        return known !== undefined && values.includes(known.value);
    }

    annotation(node: Site): ESTree.TSType | undefined {
        return Nodes.annotation(this.definition(node)?.name);
    }

    isArray(node: ESTree.Node, mode: 'array' | 'fresh' = 'array'): boolean {
        const subject = Nodes.unwrap(node);
        const origin = this.origin(subject);
        const initial = origin === subject || (origin !== undefined && origin.range[1] <= subject.range[0]) ? origin : undefined;
        const awaited = Nodes.as(initial, 'AwaitExpression');
        const value = awaited === undefined ? initial : Nodes.unwrap(awaited.argument);
        const construction = Nodes.as(value, 'CallExpression', 'NewExpression');
        const callee = construction?.callee;
        const method = Nodes.key(callee) ?? '';
        const member = this.member(callee);
        const input = construction?.arguments[0];
        const arity = member?.module === 'Array' && construction?.type === 'CallExpression' ? construction.arguments.length : -1;
        const built = ARRAY_BUILDERS.findIndex((names) => names.includes(member?.name ?? ''));
        const isOwned = input?.type === 'NewExpression' && this.isGlobal(input.callee, 'Set', 'Map');
        const receiver = Nodes.as(callee, 'MemberExpression')?.object;
        const isBuilt =
            value?.type === 'ArrayExpression' ||
            this.isGlobal(callee, 'Array') ||
            (this.isGlobal(receiver, 'Array') && (method === 'from' || method === 'of')) ||
            (receiver !== undefined && ARRAY_COPIES.has(method) && this.isArray(receiver)) ||
            (built !== -1 && arity >= built) ||
            (member?.name === 'fromIterable' && arity === 1 && (mode === 'array' || isOwned || (input !== undefined && this.isArray(input, 'fresh'))));
        return (awaited === undefined ? isBuilt : this.isGlobal(receiver, 'Array') && method === 'fromAsync') || (mode === 'array' && this.isArrayType(this.annotation(subject)));
    }

    isArrayType(annotation: ESTree.TSType | null | undefined): boolean {
        const type = Nodes.mutable(annotation);
        const name = Nodes.as(Nodes.typeName(type), 'Identifier');
        return type?.type === 'TSArrayType' || type?.type === 'TSTupleType' || (name !== undefined && (name.name === 'Array' || name.name === 'ReadonlyArray') && !this.binds(name, name.name));
    }

    isNative(callee: Site, names: readonly string[]): callee is ESTree.MemberExpression {
        return callee?.type === 'MemberExpression' && names.includes(Nodes.key(callee) ?? '') && this.isArray(callee.object);
    }

    // --- [TREE]

    children(node: ESTree.Node): readonly ESTree.Node[] {
        return (this.source.visitorKeys[node.type] ?? []).flatMap((key): unknown => Reflect.get(node, key)).filter(Nodes.isNode);
    }

    has(node: ESTree.Node, matches: (held: ESTree.Node) => boolean, enters: (child: ESTree.Node) => boolean = () => true): boolean {
        return matches(node) || this.children(node).some((child) => enters(child) && this.has(child, matches, enters));
    }

    all(node: ESTree.Node, matches: (held: ESTree.Node) => boolean, enters: (child: ESTree.Node) => boolean = () => true): readonly ESTree.Node[] {
        return [
            ...[node].filter(matches),
            ...this.children(node)
                .filter(enters)
                .flatMap((child) => this.all(child, matches, enters)),
        ];
    }

    equal(left: ESTree.Node, right: ESTree.Node): boolean {
        const ours = this.source.getTokens(left);
        const theirs = this.source.getTokens(right);
        return ours.length === theirs.length && ours.every(({ type, value }, position) => theirs[position]?.type === type && theirs[position].value === value);
    }

    isSuspended(node: ESTree.Node): boolean {
        return (!Nodes.isScoped(node) && this.has(node, Nodes.is('ThisExpression', 'Super'), (child) => !Nodes.isScoped(child))) || (!Nodes.isCallable(node) && this.has(node, Nodes.is('AwaitExpression', 'YieldExpression'), (child) => !Nodes.isCallable(child)));
    }

    // --- [HOST_MODULES]

    builtin(node: Site): { readonly source: string; readonly name: string } | undefined {
        const imported = (held: Site) => {
            const { type, node: specifier } = this.definition(held?.type === 'MemberExpression' ? this.origin(held.object) : held) ?? {};
            const declaration = type === 'ImportBinding' ? Nodes.as(specifier?.parent, 'ImportDeclaration') : undefined;
            const direct = held?.type === 'Identifier' && specifier?.type === 'ImportSpecifier' && specifier.importKind !== 'type' ? Nodes.name(specifier.imported) : undefined;
            const name = specifier?.type === 'ImportSpecifier' || held?.type !== 'MemberExpression' ? direct : Nodes.key(held);
            return declaration === undefined || declaration.importKind === 'type' || name === undefined ? undefined : { source: declaration.source.value, name };
        };
        const callee = this.origin(node);
        const member = imported(callee);
        const namespace = member === undefined && callee?.type === 'MemberExpression' ? imported(this.origin(callee.object)) : undefined;
        const specifier = (member ?? namespace)?.source;
        const source = specifier !== undefined && isBuiltin(specifier) ? specifier.replace(/^node:/v, '') : undefined;
        const promises = source === 'fs' && namespace?.name === 'promises';
        const name = member?.name ?? (promises || (source === 'timers/promises' && namespace?.name === 'scheduler') ? Nodes.key(callee) : undefined);
        return name !== undefined && source !== undefined ? { source: promises ? 'fs/promises' : source, name } : undefined;
    }

    isUrl(node: Site): boolean {
        const value = this.origin(node);
        const member = this.builtin(value);
        return this.isGlobal(value, 'URL') || (member?.source === 'url' && member.name === 'URL');
    }

    urlInput(node: Site): readonly ESTree.Argument[] | undefined {
        const call = Nodes.as(node, 'NewExpression', 'CallExpression');
        const constructor = call?.type === 'NewExpression' ? call.callee : Nodes.receiver(call, 'parse');
        return this.isUrl(constructor) ? call?.arguments : undefined;
    }

    // --- [EFFECT_MODULES]

    get imports(): readonly Import[] {
        this.#imports ??= this.source.ast.body
            .filter((statement) => statement.type === 'ImportDeclaration')
            .filter(({ source }) => FAMILY.test(source.value))
            .flatMap((declaration) => {
                const source = declaration.source.value;
                const file = source.slice(source.lastIndexOf('/') + 1);
                return this.source.getDeclaredVariables(declaration).flatMap((variable) => {
                    const specifier = variable.defs[0]?.node;
                    const named = Nodes.as(specifier, 'ImportSpecifier');
                    return specifier === undefined ? [] : [{ declaration, module: MODULE.test(file) ? file : '', name: named && Nodes.name(named.imported), source, specifier, typeOnly: declaration.importKind === 'type' || named?.importKind === 'type', variable }];
                });
            });
        return this.#imports;
    }

    get runsEffect(): boolean {
        return this.imports.some(({ typeOnly, variable }) => !typeOnly && variable.references.length > 0);
    }

    get #effectMembers() {
        const read = (source: string, module: string, node: ESTree.Node): readonly [ESTree.Node, Member] => {
            const owner = Nodes.owner(node, 'TSQualifiedName', 'left') ?? Nodes.owner(node, 'MemberExpression', 'object');
            const name = Nodes.key(owner);
            return owner !== undefined && module === '' && name !== undefined && MODULE.test(name) ? read(source, name, owner) : [name === undefined ? node : (owner ?? node), { module, name: name ?? '', source }];
        };
        const nodes = (): ReadonlyMap<ESTree.Node, Member> =>
            new Map(
                this.imports.flatMap(({ module, name, source, variable }) =>
                    variable.references.map(({ identifier }): readonly [ESTree.Node, Member] => (name === undefined || (module === '' && MODULE.test(name)) ? read(source, name ?? module, identifier) : [identifier, { module: source === 'effect' ? 'Function' : module, name, source }])),
                ),
            );
        const held = this.#members?.nodes ?? nodes();
        this.#members ??= { nodes: held, modules: Map.groupBy(held, ([, { module }]) => module) };
        return this.#members;
    }

    member(node: Site): Member | undefined {
        return node === null || node === undefined ? undefined : this.#effectMembers.nodes.get(node);
    }

    is(node: Site, selector: Selector): boolean {
        const { module = '', name = '' } = this.member(node) ?? {};
        const names = selector[module];
        return names instanceof RegExp ? names.test(name) : names?.includes(name) === true;
    }

    members(selector: Selector): readonly ESTree.Node[] {
        return Object.keys(selector)
            .flatMap((module) => this.#effectMembers.modules.get(module) ?? [])
            .flatMap(([node]) => (this.is(node, selector) ? [node] : []));
    }

    // --- [PIPES]

    steps(node: Site): readonly ESTree.Node[] {
        const call = Nodes.as(node, 'CallExpression');
        const isFunction = this.is(call?.callee, { Function: ['pipe'] });
        const subject = isFunction ? undefined : Nodes.receiver(call, 'pipe');
        return call !== undefined && (isFunction || subject !== undefined) ? [...(subject === undefined ? [] : [subject]), ...call.arguments] : [];
    }

    result(node: ESTree.Node): ESTree.Node {
        return node.parent !== null && this.steps(node.parent).at(-1) === node ? this.result(node.parent) : node;
    }

    calls(selector: Selector): readonly ESTree.Node[] {
        return this.members(selector).map((member) => this.applied(member)?.node ?? member);
    }

    #apply(node: ESTree.Node, given: ESTree.Node, subject?: ESTree.Node, rest: readonly ESTree.Node[] = []): Step {
        const callee = this.origin(given) ?? given;
        const partial = subject === undefined || subject.type === 'SpreadElement' || rest.length > 0 ? undefined : Nodes.as(callee, 'CallExpression');
        return { node, callee: partial === undefined ? callee : (this.origin(partial.callee) ?? partial.callee), subject, rest: partial?.arguments ?? rest };
    }

    #called(node: ESTree.CallExpression): Step {
        const { callee, arguments: given } = node;
        const isChained = callee.type === 'MemberExpression' && Nodes.key(callee) !== 'pipe' && this.member(callee) === undefined;
        return isChained ? { node, callee, subject: callee.object, rest: given } : this.#apply(node, callee, given[0], given.slice(1));
    }

    #stage(node: Site): Step | undefined {
        const stages = this.steps(node?.parent);
        const subject = node === null || node === undefined ? undefined : stages[stages.indexOf(node) - 1];
        return node === null || node === undefined || subject === undefined ? undefined : this.#apply(node, node, subject);
    }

    made(node: Site): Step | undefined {
        const origin = this.steps(node).at(-1) ?? this.origin(node);
        const own = Nodes.match<Step>(origin, { CallExpression: (call) => this.#called(call) }) ?? (origin && { node: origin, callee: origin, rest: [] });
        return this.#stage(node) ?? (origin === node ? own : this.made(origin));
    }

    applied(callee: ESTree.Node): Step | undefined {
        const call = Nodes.call(callee);
        const outer = Nodes.call(call);
        return this.made(outer?.arguments.length === 1 && outer.arguments[0]?.type !== 'SpreadElement' ? outer : (call ?? callee));
    }

    next(node: ESTree.Node): Step | undefined {
        const { parent } = node;
        const { call = Nodes.as(parent, 'CallExpression') } = Nodes.access(node);
        const stages = this.steps(call);
        const position = stages.indexOf(node);
        const following = position === -1 ? undefined : stages[position + 1];
        const read = call && this.#called(call);
        const outer = position === -1 || parent === null ? undefined : this.next(parent);
        return following === undefined ? (outer ?? (read?.subject === node ? read : undefined)) : this.#apply(following, following, node);
    }

    fold<A>(node: Site, module: string, unknown: A, read: (step: Step & { readonly name: string }, previous: () => A, again: (held: Site) => A) => A): A {
        return Nodes.acyclic<A>(unknown, (held, again) => {
            const step = this.made(held);
            const member = this.member(step?.callee);
            return step === undefined || member?.module !== module ? unknown : read({ ...step, name: member.name }, () => again(step.subject), again);
        })(node);
    }

    get runs(): readonly ESTree.Node[] {
        const held = this.members({ ManagedRuntime: ['make'] })
            .flatMap((member) => this.uses(Nodes.call(member) ?? member))
            .flatMap((use) => Nodes.owner(use, 'MemberExpression', 'object') ?? [])
            .filter((member) => RUNNERS.Effect.test(Nodes.key(member) ?? '') && Nodes.call(member) !== undefined);
        const direct = this.members(RUNNERS)
            .flatMap((member) => (this.member(member)?.name.endsWith('With') === true ? this.uses(member).flatMap((use) => Nodes.call(use) ?? []) : [member]))
            .flatMap((runner) => this.uses(runner))
            .filter((use) => Nodes.call(use) !== undefined || this.steps(use.parent).indexOf(use) > 0);
        return [...direct, ...held];
    }

    isIndefinite(duration: Site): boolean {
        const value = this.value(duration)?.value;
        return value === Infinity || value === 'Infinity' || this.is(this.origin(duration), { Duration: ['infinity'] });
    }

    canCancel(node: ESTree.Node): boolean {
        const result = this.result(node);
        const race = Nodes.argument(result, 1);
        const reversed = race !== undefined && this.is(this.origin(race.callee), RACES) ? { node: race, callee: race.callee, rest: race.arguments.slice(0, 1) } : undefined;
        const { node: outer, callee, rest: [option] = [] } = this.next(node) ?? reversed ?? {};
        const operation = this.member(this.origin(callee));
        const name = operation?.module === 'Effect' ? operation.name : '';
        const peer = this.made(option);
        const isOpen = this.is(peer?.callee, { Effect: ['never'] }) || (this.is(peer?.callee, { Effect: ['sleep'] }) && this.isIndefinite(peer?.subject));
        const races = this.is(this.origin(callee), RACES);
        return (
            (TIMEOUTS.has(name) && !this.isIndefinite(name === 'timeoutOrElse' ? this.property(option, 'duration') : option)) ||
            (races && peer !== undefined && !isOpen && (name !== 'race' || !this.is(peer.callee, FAILS))) ||
            (outer !== undefined && (TIMEOUTS.has(name) || races || COMPOSES_EFFECT.has(name)) && this.canCancel(outer))
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const UNARY: Partial<Record<ESTree.UnaryOperator, (inner: Static | undefined) => Static | undefined>> = {
    '-': (inner) => (typeof inner?.value === 'number' || typeof inner?.value === 'bigint' ? { value: -inner.value } : undefined),
    '!': (inner) => inner && { value: [undefined, null, false, '', 0, 0n, Number.NaN].includes(inner.value) },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Program, type Selector };
