import { type ComponentValue, isFunctionNode, isSimpleBlockNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenDelim, isTokenDimension, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Effect, Filter, Option, Predicate, Schema, SchemaGetter, Struct } from 'effect';
import type { AtRule, Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';
import { Patterns } from '#/patterns';

// --- [VALUES] ------------------------------------------------------------------------

const TRANSLATIONS = ['translate', 'transform'];
const TRACKS = { columns: ['grid-template-columns', 'grid-auto-columns'], rows: ['grid-template-rows', 'grid-auto-rows'] } as const;
const VISIBLE = ['initial', 'unset', 'visible'];
const WRITING_AXES = [
    { inline: 'overflow-x', block: 'overflow-y', modes: new Set(['horizontal-tb', 'initial', 'lr', 'lr-tb', 'rl', 'rl-tb']) },
    { inline: 'overflow-y', block: 'overflow-x', modes: new Set(['vertical-rl', 'vertical-lr', 'sideways-rl', 'sideways-lr', 'tb', 'tb-rl']) },
] as const;

// --- [TYPES] -------------------------------------------------------------------------

const UnitTable = Schema.Record(Schema.String, Schema.Array(Schema.String)).pipe(
    Schema.decodeTo(Schema.Array(Schema.Struct({ properties: Patterns, units: Schema.Array(Schema.String) })), {
        decode: SchemaGetter.transform((table) => Object.entries(table).map(([properties, units]) => ({ properties, units: units.map((unit) => unit.toLowerCase()) }))),
        encode: SchemaGetter.forbidden(() => 'compiled unit tables keep no source'),
    }),
);
type Message = 'rejectedAutoRepeat' | 'rejectedFlex';

// --- [OPERATIONS] --------------------------------------------------------------------

// --- [NO_DISALLOWED_UNITS]

const documentUnits = Schema.decodeSync(UnitTable)({ '/^(font|font-size|line-height)$/i': ['px'] });

const dimensions = (value: Value, units: ReadonlySet<string>) =>
    Value.collect(value.nodes, (node) => {
        const unit = isTokenNode(node) && isTokenDimension(node.value) ? node.value[4].unit.toLowerCase() : '';
        return { emit: units.has(unit) ? [{ unit, site: value.on(node) }] : [], recurse: !Value.isCall('url')(node) };
    });

// --- [NO_LOGICAL_PHYSICAL_TRANSLATE]

const horizontal = (nodes: readonly ComponentValue[]): readonly ComponentValue[] => {
    const [first] = Value.significant(nodes);
    return Value.isCall('if')(first) ? Value.branches(first).flatMap(({ value }) => horizontal(value)) : Array.fromNullishOr(first);
};

const moves = (nodes: readonly ComponentValue[], test: (token: CSSToken) => boolean): boolean =>
    nodes.some((node) => {
        const [simplified, ...rest] = Value.isMath(node) ? Value.simplify([node], { rawPercentages: true }) : [];
        const reduced = simplified !== undefined && rest.length === 0 && simplified.toString() !== node.toString() ? simplified : node;
        return isFunctionNode(reduced) || isSimpleBlockNode(reduced) ? moves(reduced.value, test) : isTokenNode(reduced) && test(reduced.value);
    });

const directedFamilies = (rule: Rule): readonly string[] => {
    const isDirection = Selector.isPseudo(':dir');
    const refined = Option.exists(Selector.of(rule).ast, (ast) => ast.every((parts) => parts.length === 2 && parts.some(selectorParser.isNesting) && parts.some(isDirection))) ? Nodes.owner(rule) : Option.none();
    const families = Selector.of(rule).families((node) => (isDirection(node) && selectorParser.isRoot(node.parent?.parent) ? Option.some({ wildcard: '', variant: node.value }) : Option.none()));
    return Option.match(refined, { onNone: () => families.map(({ family }) => family), onSome: (parent) => [Selector.of(parent).canonical] });
};

const outranks = (entry: Declaration, held: Declaration | undefined): boolean => held?.important !== true || entry.important === true;

// --- [NO_OVERFLOWING_GRID_TRACKS]

const flexible = Template.table<Message>([{ message: 'rejectedFlex', find: '@flex', replace: 'minmax(0, @flex)' }]);

const repeated: typeof flexible = Template.table<Message>([
    { message: 'rejectedAutoRepeat', find: 'minmax(@length, @declaration-value)', replace: 'minmax(min(100%, @length), @declaration-value)' },
    { message: 'rejectedAutoRepeat', find: '@length', replace: 'min(100%, @length)' },
]);

const alternatives = (node: ComponentValue | undefined): readonly (readonly ComponentValue[])[] => [...(Value.isCall('if')(node) ? Value.branches(node).map(({ value }) => value) : []), ...(Value.isCall('attr', 'env', 'var')(node) ? Array.fromNullishOr(Value.variable(node).fallback) : [])];

// --- [NO_UNBOUNDED_FIELD_SIZING]

const isBound = (decl: Declaration): boolean => /^(?:max-)?(?:block-size|height|inline-size|width)$/v.test(Nodes.property(decl)) && !Value.of(decl).parts.every(Value.isIdent('auto', 'fit-content', 'max-content', 'min-content', 'none', ...Value.wide));

// --- [REQUIRE_ELLIPSIS_OVERFLOW]

const overflow = (declarations: readonly Declaration[], physical: string, logical: string): string | undefined => {
    const selected = Nodes.winner(declarations, 'overflow', physical, logical);
    const parts = selected === undefined ? [] : Value.of(selected).parts;
    const [first, second = first] = parts;
    const word = Option.getOrUndefined(Value.ident(selected?.prop.toLowerCase() === 'overflow' && physical === 'overflow-y' ? second : first)) ?? '';
    const computed = selected === undefined || VISIBLE.includes(word) ? 'visible' : word;
    return parts.some(isFunctionNode) ? undefined : computed;
};

const isIneffective =
    (declarations: readonly Declaration[]) =>
    ({ inline, block }: (typeof WRITING_AXES)[number]): boolean =>
        overflow(declarations, inline, 'overflow-inline') === 'visible' && ['clip', 'visible'].includes(overflow(declarations, block, 'overflow-block') ?? '');

// --- [COMPOSITION] -------------------------------------------------------------------

const layout = [
    defineRule('no-disallowed-units', {
        messages: { rejectedDecl: (unit: string, prop: string) => `Unexpected unit "${unit}" for property "${prop}"`, rejectedQuery: (unit: string, atRule: string) => `Unexpected unit "${unit}" in @${atRule} inside Shadow DOM stylesheet` },
        primary: UnitTable,
        options: { isolated: UnitTable.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ '/.*/': ['rcap', 'rch', 'rem', 'rex', 'ric', 'rlh'] }))), ignoreProperties: Patterns, mode: Schema.Literals(['replace', 'merge']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('replace' as const))) },
        check: ({ sheet, options: { isolated, ignoreProperties, mode }, primary, found }) => {
            const document = primary === true ? documentUnits : primary;
            const shadow = mode === 'replace' ? isolated : [...document, ...isolated];
            const queried = new Set(isolated.flatMap(({ units }) => units));
            return [
                ...sheet.properties.flatMap(([property, declarations]) => {
                    const rows = ignoreProperties(property) ? [] : (sheet.isShadow ? shadow : document).filter(({ properties }) => properties(property));
                    const units = new Set(rows.flatMap((row) => row.units));
                    return units.size === 0 ? [] : declarations.flatMap((decl) => dimensions(Value.of(decl), units).map(({ unit, site }) => found('rejectedDecl', site, unit, decl.prop)));
                }),
                ...(sheet.isShadow ? sheet.at('media', 'container') : []).flatMap((atRule) => dimensions(Value.of(atRule), queried).map(({ unit, site }) => found('rejectedQuery', site, unit, atRule.name))),
            ];
        },
    }),

    defineRule('no-logical-physical-translate', {
        messages: { rejected: (selector: string, translation: string) => `Rule "${selector}" pairs logical inline placement with horizontal translation "${translation}", which ignores writing direction; add a :dir() override or a var() sign set under :dir()` },
        options: {},
        check: ({ lexer, sheet, references, found }) => {
            const translated = Map.groupBy(sheet.declared(...TRANSLATIONS), ({ parent }) => parent);
            const directed = translated.size === 0 ? [] : [...references, sheet].flatMap(({ rules }) => rules.filter((rule) => Option.isSome(Selector.of(rule).direction)));
            const overrides = Map.groupBy(
                directed.flatMap((rule) => {
                    const scope = Nodes.guards(rule).filter(Predicate.not(Nodes.isAt('layer')));
                    const declarations = Nodes.declarations(rule).filter((decl) => TRANSLATIONS.includes(Nodes.property(decl)) || Nodes.isCustom(decl));
                    return directedFamilies(rule).flatMap((family) => {
                        const isInherited = Selector.holds(family, ':root') || (sheet.isShadow && Selector.holds(family, ':host'));
                        return declarations.map((decl) => ({ family, isInherited, decl, property: Nodes.property(decl), scope }));
                    });
                }),
                ({ property }) => property,
            );
            return sheet.rules
                .filter((rule) => translated.has(rule) && Option.isNone(Selector.of(rule).direction))
                .flatMap((rule) => {
                    const { canonical, resolved } = Selector.of(rule);
                    const declarations = Nodes.declarations(rule);
                    const guards = Nodes.guards(rule);
                    const inScope = ({ scope }: { readonly scope: readonly AtRule[] }): boolean => scope.every((guard) => Nodes.isGuarded(guards, guard));
                    const isPlaced = Option.exists(resolved, (ast) => Selector.nodes(ast).some((node) => (selectorParser.isAttribute(node) || selectorParser.isClassName(node)) && Predicate.isString(node.value) && /inline-(?:end|start)$/iv.test(node.value)));
                    const isInset = declarations.some((decl) => /^inset-inline(?:-end|-start)?$/v.test(Nodes.property(decl)) && !Value.of(decl).parts.every(Value.isIdent('auto', ...Value.wide)));
                    const isDirected = (name: string): boolean => {
                        const own = Nodes.winner(declarations.filter((entry) => Nodes.property(entry) === name));
                        const isNumeric = own !== undefined && ['number', 'length-percentage'].some((type) => Value.matches(lexer, type, Value.of(own).nodes));
                        return overrides.get(name)?.some((entry) => inScope(entry) && (entry.family === canonical ? outranks(entry.decl, own) : !isNumeric && entry.isInherited)) === true;
                    };
                    return (isPlaced || isInset ? (translated.get(rule) ?? []) : [])
                        .filter((decl) => overrides.get(Nodes.property(decl))?.some((entry) => entry.decl.root() === sheet.root && entry.family === canonical && outranks(entry.decl, decl) && inScope(entry)) !== true)
                        .flatMap((decl) => {
                            const value = Value.of(decl);
                            const operands = Nodes.property(decl) === 'translate' ? horizontal(value.nodes).map((at) => ({ operand: [at], at })) : value.calls.filter(Value.isCall('translate', 'translatex', 'translate3d')).map((at) => ({ operand: Value.args(at)[0] ?? [], at }));
                            return operands
                                .filter(({ operand }) => {
                                    const reads = Value.reads(operand, { kind: 'var', guarded: true, property: ({ name }) => [name] });
                                    const isMoved = (isPlaced && reads.length > 0) || moves(operand, (token) => (isTokenPercentage(token) || (isPlaced && isTokenDimension(token))) && token[4].value !== 0);
                                    return isMoved && !reads.some(isDirected);
                                })
                                .map(({ at }) => found('rejected', value.on(at), rule.selector, at.toString()));
                        });
                });
        },
    }),

    defineRule('no-overflowing-grid-tracks', {
        fixable: true,
        messages: {
            rejectedFlex: (track: string) => `Unexpected track size "${track}" outside minmax(). Use "minmax(0, ${track})" to prevent intrinsic min-content overflow`,
            rejectedAutoRepeat: (track: string) => `Unexpected fixed minimum in "${track}" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow`,
        },
        options: { axes: Schema.Literals(Struct.keys(TRACKS)).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(Struct.keys(TRACKS)))), ignoreSelectors: Patterns },
        check: ({ sheet, options, lexer, found }) => {
            const axes = Struct.keys(TRACKS).filter((axis) => options.axes.includes(axis));
            const tracks = (value: Value, nodes: readonly ComponentValue[], rows = flexible): readonly ReturnType<typeof found>[] =>
                Value.significant(nodes).flatMap((node) => {
                    const nested = (): ReturnType<typeof tracks> => {
                        const [first = [], list = []] = isFunctionNode(node) ? Value.args(node) : [];
                        const isAutomatic = Value.isIdent('auto-fill', 'auto-fit')(Value.significant(first)[0]);
                        const floors = rows === repeated && Value.isCall('minmax')(node) ? [first] : [];
                        return Value.isCall('repeat')(node) ? tracks(value, list, isAutomatic ? repeated : flexible) : [...floors, ...alternatives(node)].flatMap((branch) => tracks(value, branch, rows));
                    };
                    return rows(value, node, lexer).pipe(
                        Option.filter(({ message, bindings }) => {
                            const type = message === 'rejectedFlex' ? 'flex' : 'length';
                            return Value.simplify(bindings.get(type)?.nodes ?? []).some((size) => isTokenNode(size) && isTokenDimension(size.value) && (type === 'flex' || size.value[4].value > 0) && Value.matches(lexer, type, [size]));
                        }),
                        Option.match({ onNone: nested, onSome: ({ message, edits }) => [found(message, value.on(node, edits), node.toString())] }),
                    );
                });
            const shorthand = (value: Value, nodes: readonly ComponentValue[]): ReturnType<typeof tracks> => {
                const slash = nodes.findIndex((node) => isTokenNode(node) && isTokenDelim(node.value) && node.value[4].value === '/');
                const [only, ...others] = Value.significant(nodes);
                const branches = slash === -1 && others.length === 0 ? alternatives(only) : [];
                const lists = slash === -1 ? { rows: nodes, columns: [] } : { rows: nodes.slice(0, slash), columns: nodes.slice(slash + 1) };
                return branches.length > 0 ? branches.flatMap((branch) => shorthand(value, branch)) : axes.flatMap((axis) => tracks(value, lists[axis]));
            };
            return [...sheet.declared('grid', 'grid-template').map((decl) => [decl, shorthand] as const), ...sheet.declared(...axes.flatMap((axis) => TRACKS[axis])).map((decl) => [decl, tracks] as const)]
                .filter(([decl]) => !Option.exists(Nodes.owner(decl), (rule) => options.ignoreSelectors(rule.selector) || options.ignoreSelectors(Selector.of(rule).canonical)))
                .flatMap(([decl, inspect]) => inspect(Value.of(decl), Value.of(decl).nodes));
        },
    }),

    defineRule('no-unbounded-field-sizing', {
        messages: { rejected: 'A field sized by its content grows with every character. Give it a maximum size, such as "max-inline-size: 40ch"' },
        options: {},
        check: ({ sheet, found }) =>
            sheet
                .declared('field-sizing')
                .filter((decl) => Value.of(decl).idents.has('content') && Option.exists(Nodes.owner(decl), (owner) => Selector.of(owner).subjects?.isSubsetOf(new Set(['select'])) !== true && !sheet.related(owner).element.flatMap(Nodes.declarations).some(isBound)))
                .map((decl) => found('rejected', decl)),
    }),

    defineRule('require-ellipsis-overflow', {
        messages: { rejected: 'Set non-visible inline overflow to make "text-overflow: ellipsis" take effect' },
        options: {},
        check: ({ sheet, references, found }) =>
            sheet
                .declared('text-overflow')
                .filter((decl) => Value.of(decl).idents.has('ellipsis') && !Nodes.guards(decl).some(Nodes.isKeyframes))
                .filter((decl) => {
                    const [inner, [owner]] = Array.span(Nodes.ancestors(decl), (node) => node.type !== 'rule');
                    const family = owner?.type === 'rule' ? Selector.of(owner).canonical : undefined;
                    const [comparable, uncertain] = Array.partition(
                        owner?.type === 'rule' ? sheet.related(owner).element : [],
                        Filter.fromPredicate((rule: Rule) => Selector.of(rule).canonical === family && Nodes.covers(rule, decl)),
                    );
                    const declarations = [...inner, ...comparable].flatMap(Nodes.declarations).toSorted((left, right) => Nodes.offset(left) - Nodes.offset(right));
                    const outside = [...uncertain, ...(family === undefined ? [] : references.flatMap((entry) => entry.selecting(family)))].flatMap(Nodes.declarations);
                    const writing = Nodes.winner(declarations, 'writing-mode');
                    const [mode = 'initial'] = writing === undefined ? [] : [...Value.of(writing).idents, ''];
                    const isInherited = writing === undefined && [sheet, ...references].some((entry) => entry.declared('writing-mode').length > 0);
                    const axes = WRITING_AXES.filter(({ modes }) => isInherited || modes.has(mode));
                    const isOverridden = outside.some((entry) => {
                        const property = Nodes.property(entry);
                        const changesMode = (property === 'all' || property === 'writing-mode') && !WRITING_AXES.every(isIneffective(declarations));
                        return changesMode || (/^(?:all|overflow(?:-(?:block|inline|x|y))?)$/v.test(property) && !Value.of(entry).parts.every(Value.isIdent(...VISIBLE)));
                    });
                    return Nodes.winner(declarations, 'text-overflow') === decl && (axes.length === 0 ? WRITING_AXES : axes).every(isIneffective(declarations)) && !isOverridden;
                })
                .map((decl) => found('rejected', decl)),
    }),
];

// --- [EXPORTS] -----------------------------------------------------------------------

export { layout };
