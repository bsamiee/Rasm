import { type LayerName, parse } from '@csstools/cascade-layer-name-parser';
import { type FunctionNode, isFunctionNode, isTokenNode, parseListOfComponentValues } from '@csstools/css-parser-algorithms';
import { isTokenIdent, isTokenString } from '@csstools/css-tokenizer';
import { parseFromTokens, parseFunctionParameters } from '@csstools/custom-function-parser';
import { parseCustomMediaFromTokens } from '@csstools/media-query-list-parser';
import { Array, Data, Function, HashSet, Match, Option } from 'effect';
import type { AnyNode, AtRule, ChildNode, Container, Declaration, Root, Rule } from 'postcss';
import type { PostcssResult } from 'stylelint';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEYFRAMES = /^(?:-[a-z]+-)?keyframes$/iu;
const SUBSTITUTIONS = new Set(['var', 'env', 'attr', 'if']);
const POSSIBLY_DISCRETE = new Set(['allow-discrete', 'inherit', 'revert', 'revert-layer']);
const IMPORT_CONDITIONS = new Set(['layer', 'supports']);

// --- [MODELS] --------------------------------------------------------------------------

class Registry extends Data.Class<{
    readonly customProperties: ReadonlySet<string>;
    readonly typedProperties: ReadonlySet<string>;
    readonly customMedia: ReadonlySet<string>;
    readonly layers: HashSet.HashSet<readonly string[]>;
    readonly layerScopes: HashSet.HashSet<readonly string[]>;
    readonly scrollStateContainer: boolean;
}> {
    static of(sheet: Sheet): Registry {
        const registrations = sheet.at('property').flatMap((property) => Array.fromOption(Sheet.registration(property)));
        const order = sheet.layerStatements.flatMap((atRule) => Sheet.layerNames(Value.of(atRule)).map((name) => Sheet.layerSteps(atRule, name)));
        return new Registry({
            customProperties: new Set([...sheet.customProperties.filter((decl) => Option.isNone(Sheet.enclosingFunction(decl))).map(Sheet.property), ...registrations.flatMap(({ names }) => names)]),
            typedProperties: new Set(registrations.filter(({ syntax }) => syntax !== undefined && syntax.text.length > 0 && syntax.text !== '*').flatMap(({ names }) => names)),
            customMedia: new Set(sheet.at('custom-media').flatMap((atRule) => Array.fromOption(Sheet.customMedia(Value.of(atRule))).map((media) => media.getName()))),
            layers: HashSet.fromIterable(order.flatMap((steps) => steps.slice(1).map(({ segments }) => segments))),
            layerScopes: HashSet.fromIterable(order.flatMap((steps) => steps.slice(0, -1).map(({ segments }) => segments))),
            scrollStateContainer: sheet.declared('container', 'container-type').some((decl) => Value.of(decl).idents.has('scroll-state')),
        });
    }

    static merge(registries: readonly Registry[]): Registry {
        return new Registry({
            customProperties: new Set(registries.flatMap((entry) => [...entry.customProperties])),
            typedProperties: new Set(registries.flatMap((entry) => [...entry.typedProperties])),
            customMedia: new Set(registries.flatMap((entry) => [...entry.customMedia])),
            layers: HashSet.fromIterable(registries.flatMap((entry) => [...entry.layers])),
            layerScopes: HashSet.fromIterable(registries.flatMap((entry) => [...entry.layerScopes])),
            scrollStateContainer: registries.some((entry) => entry.scrollStateContainer),
        });
    }

    unorderedLayer(steps: ReturnType<typeof Sheet.layerSteps>): Option.Option<string> {
        return Array.findFirst(Array.zip(steps, steps.slice(1)), ([scope, layer]) => HashSet.has(this.layerScopes, scope.segments) && !HashSet.has(this.layers, layer.segments)).pipe(Option.map(([, layer]) => layer.label));
    }
}

class Sheet extends Data.Class<{ readonly root: Root; readonly nodes: readonly ChildNode[]; readonly revision: number }> {
    // --- [INDEX]

    static readonly #held = new WeakMap<Root, Sheet>();
    static readonly #calls = Function.memoize(({ nodes }: Sheet) =>
        Map.groupBy(
            nodes.flatMap((node) => ((node.type === 'decl' && node.value.includes('(')) || (node.type === 'atrule' && node.params.includes('(')) ? Value.calls(Value.of(node).nodes).map((call) => ({ value: Value.of(node), call })) : [])),
            ({ call }) => Value.callee(call),
        ),
    );
    static readonly #selectors = Function.memoize(({ rules }: Sheet) => Map.groupBy(rules, (rule) => Selector.of(rule).canonical));
    static readonly #registry = Function.memoize(Registry.of);
    static readonly #references = Function.memoize((roots: readonly Root[]) => Registry.merge(roots.map((root) => Sheet.index(root).registry)));

    readonly rules = this.nodes.filter((node) => node.type === 'rule');
    readonly containers = [this.root, ...this.nodes.filter((node) => node.type === 'rule' || node.type === 'atrule')];
    readonly properties = [
        ...Map.groupBy(
            this.nodes.filter((node) => node.type === 'decl'),
            Sheet.property,
        ),
    ];
    readonly #declarations = new Map(this.properties);
    readonly #atRules = Map.groupBy(
        this.nodes.filter((node) => node.type === 'atrule'),
        ({ name }) => name.toLowerCase(),
    );
    readonly shadow = this.rules.some(Selector.isShadow);

    static index(root: Root, { fixersData, rangesOfComputedEditInfos }: Pick<PostcssResult['stylelint'], 'fixersData' | 'rangesOfComputedEditInfos'> = { fixersData: {}, rangesOfComputedEditInfos: [] }): Sheet {
        const revision = Object.values(fixersData).reduce((total, count) => total + count, rangesOfComputedEditInfos.length);
        const held = Sheet.#held.get(root);
        const sheet = held?.revision === revision ? held : new Sheet({ root, nodes: Sheet.descendants(root), revision });
        Sheet.#held.set(root, sheet);
        return sheet;
    }

    static descendants(container: Container): readonly ChildNode[] {
        return (container.nodes ?? []).flatMap((child) => ('nodes' in child ? [child, ...Sheet.descendants(child)] : [child]));
    }

    get registry(): Registry {
        return Sheet.#registry(this);
    }

    resolve(references: readonly Root[]): Registry {
        return Registry.merge([Sheet.#references(references), this.registry]);
    }

    declared(...properties: readonly string[]): readonly Declaration[] {
        return properties.flatMap((property) => this.#declarations.get(property) ?? []);
    }

    get customProperties(): readonly Declaration[] {
        return this.properties.flatMap(([property, declarations]) => (property.startsWith('--') ? declarations : []));
    }

    at(...names: readonly string[]): readonly AtRule[] {
        return names.flatMap((name) => this.#atRules.get(name) ?? []);
    }

    get keyframes(): readonly AtRule[] {
        return [...this.#atRules].flatMap(([name, atRules]) => (KEYFRAMES.test(name) ? atRules : []));
    }

    calls(...names: readonly string[]): readonly { readonly value: Value; readonly call: FunctionNode }[] {
        return names.flatMap((name) => Sheet.#calls(this).get(name) ?? []);
    }

    selecting(canonical: string): readonly Rule[] {
        return Sheet.#selectors(this).get(canonical) ?? [];
    }

    // --- [MEDIA]

    static readonly customMedia = Function.memoize(({ nodes }: Value) => parsed(parseCustomMediaFromTokens(nodes.flatMap((node) => node.tokens()))));

    static readonly #features = Function.memoize((value: Value) =>
        Match.value(Sheet.isAt('custom-media')(value.node)).pipe(
            Match.when(true, () => Array.fromOption(Sheet.customMedia(value)).flatMap(Value.media)),
            Match.orElse(() => Value.media(Sheet.isAt('import')(value.node) ? Array.dropWhile(Value.significant(value.nodes).slice(1), (part) => IMPORT_CONDITIONS.has(Value.callee(part) ?? '') || Option.contains(Value.ident(part), 'layer')) : value.nodes)),
        ),
    );

    get mediaFeatures() {
        return [
            ...this.at('import', 'custom-media', 'media').flatMap((atRule) => Sheet.#features(Value.of(atRule)).map((feature) => ({ value: Value.of(atRule), feature }))),
            ...this.calls('media').flatMap(({ value, call }) => (value.node.type === 'decl' ? Value.media(call).map((feature) => ({ value, feature })) : [])),
        ];
    }

    // --- [ANCESTRY]

    static isAt(name: string) {
        return (node: AnyNode): node is AtRule => node.type === 'atrule' && node.name.toLowerCase() === name;
    }

    static isKeyframes(node: AnyNode): boolean {
        return node.type === 'atrule' && KEYFRAMES.test(node.name);
    }

    static ancestors(node: AtRule | Declaration | Rule): readonly (AtRule | Root | Rule)[] {
        return Array.unfold(node.parent, (current) => Option.map(Option.fromNullishOr(current), (held) => [held, held.type === 'root' ? undefined : held.parent] as const));
    }

    static guards(node: AtRule | Declaration | Rule): readonly AtRule[] {
        return Sheet.ancestors(node).filter((ancestor) => ancestor.type === 'atrule');
    }

    related(rule: Rule): { readonly element: readonly Rule[]; readonly enclosing: readonly Rule[] } {
        const chain = [rule, ...Sheet.ancestors(rule).filter((node) => node.type === 'rule')];
        const outside = chain.findIndex((entry) => !Selector.of(entry).refines) + 1;
        const peers = (rules: readonly Rule[]): readonly Rule[] => rules.flatMap((entry) => this.selecting(Selector.of(entry).canonical));
        const element = new Set(peers(outside === 0 ? chain : chain.slice(0, outside)));
        return { element: [...element], enclosing: [...new Set(outside === 0 ? [] : peers(chain.slice(outside))).difference(element)] };
    }

    // --- [DECLARATIONS]

    static property({ prop }: Declaration): string {
        const [token] = prop.includes('\\') ? Value.parse(prop) : [];
        const name = isTokenNode(token) && isTokenIdent(token.value) ? token.value[4].value : prop;
        return name.startsWith('--') ? name : name.toLowerCase();
    }

    static isCustom(decl: Declaration): boolean {
        return Sheet.property(decl).startsWith('--');
    }

    static declarations(container: Container): readonly Declaration[] {
        return (container.nodes ?? []).filter((child) => child.type === 'decl');
    }

    static winner(declarations: readonly Declaration[], ...properties: readonly string[]): Declaration | undefined {
        const matching = properties.length === 0 ? declarations : declarations.filter((decl) => properties.includes(Sheet.property(decl)) || Sheet.property(decl) === 'all');
        return matching.findLast(({ important }) => important) ?? matching.at(-1);
    }

    static transitions(declarations: readonly Declaration[]) {
        return Array.fromNullishOr(Sheet.winner(declarations, 'transition', 'transition-property')).flatMap((node) => {
            const modes = Array.fromNullishOr(Sheet.winner(declarations, 'transition', 'transition-behavior')).flatMap((behavior) => Value.split(Value.of(behavior).nodes, 'comma'));
            const mayAllow = (tokens: Value['nodes'] = []): boolean => tokens.some((token) => Option.exists(Value.ident(token), (name) => POSSIBLY_DISCRETE.has(name)) || (isFunctionNode(token) && (SUBSTITUTIONS.has(token.getName().toLowerCase()) || token.getName().startsWith('--'))));
            return Value.split(Value.of(node).nodes, 'comma').flatMap((tokens, index) => (modes.length > 0 && mayAllow(modes[index % modes.length]) ? [] : [{ value: Value.of(node), tokens }]));
        });
    }

    // --- [LAYERS]

    static readonly layerNames = Function.memoize(({ source }: Value): readonly LayerName[] => parse(source));

    get layerStatements(): readonly AtRule[] {
        return this.at('layer').filter((atRule) => atRule.nodes === undefined && Sheet.ancestors(atRule).every((ancestor) => ancestor.type === 'root' || (Sheet.isAt('layer')(ancestor) && ancestor.params.length > 0)));
    }

    static layerOf(node: AtRule | Declaration | Rule): LayerName | undefined {
        return Sheet.ancestors(node)
            .flatMap((ancestor) => (Sheet.isAt('layer')(ancestor) ? Sheet.layerNames(Value.of(ancestor)).slice(0, 1) : []))
            .reduce<LayerName | undefined>((inner, outer) => (inner === undefined ? outer : outer.concat(inner)), undefined);
    }

    static layerSteps(atRule: AtRule, name: LayerName) {
        const parent = Sheet.layerOf(atRule);
        return Array.map(
            Array.prepend(
                name.segments().map((_, index) => parent?.concat(name.slice(0, index + 1)) ?? name.slice(0, index + 1)),
                parent,
            ),
            (layer) => ({ segments: layer?.segments() ?? [], label: layer?.name() ?? '' }),
        );
    }

    static isWithinLayer(node: Declaration | Rule, layers: ReadonlySet<string>): boolean {
        return layers.has(Sheet.layerOf(node)?.segments()[0]?.toLowerCase() ?? '');
    }

    // --- [REGISTRATIONS]

    static readonly signature = Function.memoize(({ nodes }: Value) => parsed(parseFromTokens(nodes.flatMap((node) => node.tokens()))));

    static enclosingFunction(node: AtRule | Declaration): Option.Option<AtRule> {
        return Array.findFirst(Sheet.guards(node), Sheet.isAt('function'));
    }

    static registration(property: AtRule): Option.Option<{ readonly names: readonly string[]; readonly syntax: { readonly text: string; readonly value: Value | undefined } | undefined; readonly initialValue: (Pick<Value, 'nodes'> & { readonly value: Value }) | undefined }> {
        const prelude = Value.of(property);
        const descriptor = (name: string): Value | undefined => Array.fromNullishOr(Sheet.declarations(property).findLast((decl) => Sheet.property(decl) === name)).map(Value.of)[0];
        const [syntax, initialValue] = [descriptor('syntax'), descriptor('initial-value')];
        const text = syntax?.nodes.find((item) => isTokenNode(item) && isTokenString(item.value));
        return property.nodes === undefined
            ? parsed(parseFunctionParameters([...prelude.nodes])).pipe(
                  Option.filter(({ length }) => length === 1),
                  Option.flatMap(Array.head),
                  Option.map((parameter) => ({
                      names: [parameter.getName()],
                      syntax: { text: parameter.getParameterType(), value: undefined },
                      initialValue: parameter.colon === null ? undefined : { value: prelude, nodes: parseListOfComponentValues(parameter.defaultValue) },
                  })),
              )
            : Option.some({
                  names: prelude.nodes.flatMap((item) => Array.fromOption(Value.dashed(item)).map(({ name }) => name)),
                  syntax: isTokenNode(text) && isTokenString(text.value) ? { text: text.value[4].value.trim(), value: syntax } : undefined,
                  initialValue: initialValue === undefined ? undefined : { value: initialValue, nodes: initialValue.nodes },
              });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsed = <A>(value: A | false): Option.Option<A> => Option.liftPredicate(value, (held): held is A => held !== false);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sheet };
