import { type ComponentValue, isFunctionNode, isSimpleBlockNode } from '@csstools/css-parser-algorithms';
import { isTokenDelim, isTokenDimension, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Effect, Filter, Predicate, Schema, SchemaGetter, Struct } from 'effect';
import type { Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';
import { Patterns } from '#/patterns';

// --- [VALUES] --------------------------------------------------------------------------

const TRANSLATIONS = ['translate', 'transform'];
const TRACKS = { columns: ['grid-template-columns', 'grid-auto-columns'], rows: ['grid-template-rows', 'grid-auto-rows'] } as const;
const VISIBLE = ['initial', 'unset', 'visible'];
const WRITING_AXES = [
    { inline: 'overflow-x', block: 'overflow-y', modes: new Set(['horizontal-tb', 'initial', 'lr', 'lr-tb', 'rl', 'rl-tb']) },
    { inline: 'overflow-y', block: 'overflow-x', modes: new Set(['vertical-rl', 'vertical-lr', 'sideways-rl', 'sideways-lr', 'tb', 'tb-rl']) },
] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const UnitTable = Schema.Record(Schema.String, Schema.Array(Schema.String)).pipe(
    Schema.decodeTo(Schema.Array(Schema.Struct({ properties: Patterns, units: Schema.Array(Schema.String) })), {
        decode: SchemaGetter.transform((table) => Object.entries(table).map(([properties, units]) => ({ properties, units: units.map((unit) => unit.toLowerCase()) }))),
        encode: SchemaGetter.forbidden(() => 'compiled unit tables keep no source'),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NO_DISALLOWED_UNITS]

const documentUnits = Schema.decodeSync(UnitTable)({ '/^(font|font-size|line-height)$/i': ['px'] });

const findDimensions = (value: Value, units: ReadonlySet<string>) =>
    Value.within(value.nodes, Value.isCall('url', 'supports', 'style', 'media')).flatMap((node) => {
        const unit = Value.token(node, isTokenDimension)?.[4].unit.toLowerCase() ?? '';
        return units.has(unit) ? [{ unit, site: value.on(node) }] : [];
    });

// --- [NO_LOGICAL_PHYSICAL_TRANSLATE]

const readHorizontalValues = (nodes: readonly ComponentValue[]): readonly ComponentValue[] => {
    const [first] = Value.significant(nodes);
    return Value.isSubstitution(first) ? Value.alternatives(first).flatMap(readHorizontalValues) : Array.fromNullishOr(first);
};

const readOperands = (decl: Declaration): readonly { readonly operand: readonly ComponentValue[]; readonly node: ComponentValue }[] => {
    const { nodes } = Value.of(decl);
    return Nodes.property(decl) === 'translate'
        ? readHorizontalValues(nodes).map((node) => ({ operand: [node], node }))
        : Value.within(nodes, Value.isCall('style', 'supports', 'media'))
              .filter(Value.isCall('translate', 'translatex', 'translate3d'))
              .map((node) => ({ operand: Value.args(node)[0] ?? [], node }));
};

const isMoving = (nodes: readonly ComponentValue[]): boolean =>
    nodes.some((node) => {
        const [reduced = node] = Value.simplify([node], { rawPercentages: true });
        const operands = isFunctionNode(reduced) || isSimpleBlockNode(reduced) ? reduced.value : [];
        return Value.isSubstitution(reduced) ? Value.alternatives(reduced).some(isMoving) : (Value.token(reduced, isTokenPercentage)?.[4].value ?? 0) !== 0 || isMoving(operands);
    });

const readFamilies = (rule: Rule): readonly string[] => {
    const isDirection = Selector.isPseudo(':dir');
    const selector = Selector.of(rule);
    const isRefined = selector.ast?.every((parts) => parts.length === 2 && parts.some(selectorParser.isNesting) && parts.some(isDirection));
    const variants = selector.families((node) => (isDirection(node) && selectorParser.isRoot(node.parent?.parent) ? { wildcard: '', variant: node.value } : undefined));
    const parent = isRefined === true ? Nodes.owner(rule) : undefined;
    return parent === undefined ? variants.map(({ family }) => family) : [Selector.of(parent).canonical];
};

const hasPrecedence = (later: Declaration, own: Declaration | undefined): boolean => own?.important !== true || later.important === true;

// --- [NO_OVERFLOWING_GRID_TRACKS]

const splitAxes = (nodes: readonly ComponentValue[]): readonly Record<keyof typeof TRACKS, readonly ComponentValue[]>[] => {
    const slash = nodes.findIndex((node) => Value.token(node, isTokenDelim)?.[4].value === '/');
    const [only, ...others] = Value.significant(nodes);
    const branches = others.length === 0 ? Value.alternatives(only) : [];
    return branches.length > 0 ? branches.flatMap(splitAxes) : [slash === -1 ? { rows: nodes, columns: [] } : { rows: nodes.slice(0, slash), columns: nodes.slice(slash + 1) }];
};

// --- [REQUIRE_ELLIPSIS_OVERFLOW]

const hasEllipsis = (nodes: readonly ComponentValue[]): boolean => nodes.some((node) => Value.isIdent('ellipsis')(node) || Value.alternatives(node).some(hasEllipsis));

const computeOverflow = (declarations: readonly Declaration[], physical: string, logical: string): string | undefined => {
    const selected = Nodes.winner(declarations, 'overflow', physical, logical);
    const parts = selected === undefined ? [] : Value.of(selected).parts;
    const [first, second = first] = parts;
    const word = Value.ident(selected !== undefined && Nodes.property(selected) === 'overflow' && physical === 'overflow-y' ? second : first) ?? '';
    const computed = selected === undefined || VISIBLE.includes(word) ? 'visible' : word;
    return parts.some(isFunctionNode) ? undefined : computed;
};

const isIneffective =
    (declarations: readonly Declaration[]) =>
    ({ inline, block }: (typeof WRITING_AXES)[number]): boolean =>
        computeOverflow(declarations, inline, 'overflow-inline') === 'visible' && ['clip', 'visible'].includes(computeOverflow(declarations, block, 'overflow-block') ?? '');

// --- [COMPOSITION] ---------------------------------------------------------------------

const layout = [
    defineRule('no-disallowed-units', {
        messages: { rejectedDecl: (unit: string, prop: string) => `Unexpected unit "${unit}" for property "${prop}"`, rejectedQuery: (unit: string, atRule: string) => `Unexpected unit "${unit}" in @${atRule} inside Shadow DOM stylesheet` },
        primary: UnitTable,
        options: { isolated: UnitTable.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ '/.*/': ['rcap', 'rch', 'rem', 'rex', 'ric', 'rlh'] }))), ignoreProperties: Patterns, mode: Schema.Literals(['replace', 'merge']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('replace' as const))) },
        check: ({ sheet, options: { isolated, ignoreProperties, mode }, primary, report }) => {
            const document = primary === true ? documentUnits : primary;
            const shadow = { replace: isolated, merge: [...document, ...isolated] }[mode];
            const queryUnits = new Set(isolated.flatMap(({ units }) => units));
            return [
                ...[...sheet.properties].flatMap(([property, declarations]) => {
                    const rows = ignoreProperties(property) ? [] : (sheet.isShadow ? shadow : document).filter(({ properties }) => properties(property));
                    const units = new Set(rows.flatMap((row) => row.units));
                    return units.size === 0 ? [] : declarations.flatMap((decl) => findDimensions(Value.of(decl), units).map(({ unit, site }) => report('rejectedDecl', site, unit, decl.prop)));
                }),
                ...(sheet.isShadow ? sheet.at('container') : []).flatMap((atRule) => findDimensions(Value.of(atRule), queryUnits).map(({ unit, site }) => report('rejectedQuery', site, unit, atRule.name))),
            ];
        },
    }),

    defineRule('no-logical-physical-translate', {
        messages: { rejected: (selector: string, translation: string) => `Rule "${selector}" pairs logical inline placement with horizontal translation "${translation}", which ignores writing direction. Use a :dir() override or a var() sign set under :dir()` },
        check: ({ lexer, sheet, sheets, report }) => {
            const translations = sheet.declared(...TRANSLATIONS).flatMap((decl) => (Nodes.isRule(decl.parent) && !Selector.of(decl.parent).isDirected ? [{ decl, rule: decl.parent }] : []));
            const rules = translations.length === 0 ? [] : sheets.flatMap((entry) => entry.rules).filter((rule) => Selector.of(rule).isDirected);
            const overrides = rules.flatMap((rule) => {
                const scope = Nodes.guards(rule).filter(Predicate.not(Nodes.isAt('layer')));
                const declarations = Nodes.declarations(rule).filter((decl) => TRANSLATIONS.includes(Nodes.property(decl)) || Nodes.isCustom(decl));
                return readFamilies(rule).flatMap((family) => {
                    const isInherited = Selector.holds(family, ':root') || (sheet.isShadow && Selector.holds(family, ':host'));
                    return declarations.map((decl) => ({ family, isInherited, decl, property: Nodes.property(decl), scope }));
                });
            });
            const overridesByFamily = Map.groupBy(overrides, ({ family }) => family);
            const inheritedOverrides = overrides.filter(({ isInherited }) => isInherited);
            return translations.flatMap(({ decl, rule }) => {
                const { canonical } = Selector.of(rule);
                const declarations = Nodes.declarations(rule);
                const guards = Nodes.guards(rule);
                const isApplicable = ({ scope }: (typeof overrides)[number]): boolean => scope.every((guard) => Nodes.isGuarded(guards, guard));
                const directedOverrides = (overridesByFamily.get(canonical) ?? []).filter(isApplicable);
                const writing = Nodes.winner(declarations, 'writing-mode');
                const isVertical = writing !== undefined && WRITING_AXES.some(({ inline, modes }) => inline === 'overflow-y' && !Value.of(writing).idents.isDisjointFrom(modes));
                const isInset = ['inset-inline-start', 'inset-inline-end'].some((property, index) => {
                    const entry = Nodes.winner(declarations, 'inset-inline', property);
                    const parts = entry === undefined ? [] : Value.of(entry).parts;
                    const inset = parts[index] ?? parts[0];
                    return inset !== undefined && !Value.isIdent('auto', ...Value.wide)(inset);
                });
                const isOverridden = directedOverrides.some((entry) => entry.property === Nodes.property(decl) && entry.decl.root() === sheet.root && hasPrecedence(entry.decl, decl));
                const isDirected = (name: string): boolean => {
                    const local = Nodes.winner(declarations, name);
                    const isNumeric = local !== undefined && ['number', 'length-percentage'].some((type) => Value.matches(lexer, type, Value.of(local).nodes));
                    return directedOverrides.some((entry) => entry.property === name && hasPrecedence(entry.decl, local)) || (!isNumeric && inheritedOverrides.some((entry) => entry.property === name && entry.family !== canonical && isApplicable(entry)));
                };
                return (isInset && !isVertical && !isOverridden && Nodes.winner(declarations, Nodes.property(decl)) === decl ? readOperands(decl) : [])
                    .filter(({ operand }) => {
                        const reads = Value.reads(operand);
                        return isMoving(operand) && !reads.some(({ name }) => isDirected(name));
                    })
                    .map(({ node }) => report('rejected', Value.of(decl).on(node), rule.selector, Value.text([node])));
            });
        },
    }),

    defineRule('no-overflowing-grid-tracks', {
        messages: { rejectedFlex: (track: string) => `Track "${track}" outside minmax() has an automatic minimum. Use minmax(0, ${track}) to let it shrink below its content`, rejectedAutoRepeat: (track: string) => `The fixed minimum in "${track}" can exceed the container. Limit it with min(100%, …)` },
        options: { axes: Schema.Literals(Struct.keys(TRACKS)).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(Struct.keys(TRACKS)))), ignoreSelectors: Patterns },
        check: ({ sheet, options, lexer, report }) => {
            const axes = Struct.keys(TRACKS).filter((axis) => options.axes.includes(axis));
            const tracks = (value: Value, nodes: readonly ComponentValue[], type: 'flex' | 'length' = 'flex'): readonly ReturnType<typeof report>[] =>
                Value.significant(nodes).flatMap((node) => {
                    const minimum = type === 'length' && Value.isCall('minmax')(node) ? Value.args(node)[0] : undefined;
                    const sizes = Value.simplify(minimum ?? [node]);
                    const dimension = Value.token(sizes[0], isTokenDimension);
                    const isRisk = dimension !== undefined && (type === 'flex' || dimension[4].value > 0) && Value.matches(lexer, type, sizes);
                    const nested = (): ReturnType<typeof tracks> => {
                        const [count = [], list = []] = Value.isCall('repeat')(node) ? Value.args(node) : [];
                        const branches = minimum === undefined ? Value.alternatives(node) : [minimum];
                        return list.length > 0 ? tracks(value, list, Value.isIdent('auto-fill', 'auto-fit')(Value.significant(count)[0]) ? 'length' : 'flex') : branches.flatMap((branch) => tracks(value, branch, type));
                    };
                    return isRisk ? [report(type === 'flex' ? 'rejectedFlex' : 'rejectedAutoRepeat', value.on(node), Value.text([node]))] : nested();
                });
            const lists = [...sheet.declared('grid', 'grid-template').map((decl) => ({ decl, nodes: splitAxes(Value.of(decl).nodes).flatMap((entry) => axes.map((axis) => entry[axis])) })), ...sheet.declared(...axes.flatMap((axis) => TRACKS[axis])).map((decl) => ({ decl, nodes: [Value.of(decl).nodes] }))];
            return lists
                .filter(({ decl }) => {
                    const rule = Nodes.owner(decl);
                    return rule === undefined || !(options.ignoreSelectors(rule.selector) || options.ignoreSelectors(Selector.of(rule).canonical));
                })
                .flatMap(({ decl, nodes }) => nodes.flatMap((list) => tracks(Value.of(decl), list)));
        },
    }),

    defineRule('require-ellipsis-overflow', {
        messages: { rejected: 'Set non-visible inline overflow to make "text-overflow: ellipsis" take effect' },
        check: ({ sheet, sheets, report }) =>
            sheet
                .declared('text-overflow')
                .filter((decl) => hasEllipsis(Value.of(decl).nodes) && !Nodes.guards(decl).some(Nodes.isKeyframes))
                .filter((decl) => {
                    const [inner, [owner]] = Array.span(Nodes.ancestors(decl), Predicate.not(Nodes.isRule));
                    const family = Nodes.isRule(owner) ? Selector.of(owner).canonical : undefined;
                    const [sameConditionRules, otherRules] = Array.partition(
                        Nodes.isRule(owner) ? sheet.related(owner).element : [],
                        Filter.fromPredicate((rule: Rule) => Selector.of(rule).canonical === family && Nodes.covers(rule, decl)),
                    );
                    const declarations = [...inner, ...sameConditionRules].flatMap(Nodes.declarations).toSorted((left, right) => Nodes.offset(left) - Nodes.offset(right));
                    const otherDeclarations = [...otherRules, ...(family === undefined ? [] : sheets.slice(1).flatMap((entry) => entry.selecting(family)))].flatMap(Nodes.declarations);
                    const writing = Nodes.winner(declarations, 'writing-mode');
                    const [mode = 'initial'] = writing === undefined ? [] : [...Value.of(writing).idents, ''];
                    const isInherited = writing === undefined && sheets.some((entry) => entry.declared('writing-mode').length > 0);
                    const axes = WRITING_AXES.filter(({ modes }) => isInherited || modes.has(mode));
                    const isOverridden = otherDeclarations.some((entry) => {
                        const property = Nodes.property(entry);
                        const changesMode = (property === 'all' || property === 'writing-mode') && !WRITING_AXES.every(isIneffective(declarations));
                        return changesMode || (/^(?:all|overflow(?:-(?:block|inline|x|y))?)$/v.test(property) && !Value.of(entry).parts.every(Value.isIdent(...VISIBLE)));
                    });
                    return Nodes.winner(declarations, 'text-overflow') === decl && (axes.length === 0 ? WRITING_AXES : axes).every(isIneffective(declarations)) && !isOverridden;
                })
                .map((decl) => report('rejected', decl)),
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { layout };
