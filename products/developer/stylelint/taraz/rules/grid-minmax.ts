import { calc } from '@csstools/css-calc';
import { type ComponentValue, type FunctionNode, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenComma, isTokenDelim, isTokenDimension } from '@csstools/css-tokenizer';
import { Array, Effect, Match, Option, Schema, Struct } from 'effect';
import type { PostcssResult } from 'stylelint';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Track = { readonly message: keyof typeof REWRITES; readonly track: ComponentValue; readonly floor: ComponentValue };

// --- [CONSTANTS] -----------------------------------------------------------------------

const AXES = { columns: new Set(['grid-template-columns', 'grid-auto-columns']), rows: new Set(['grid-template-rows', 'grid-auto-rows']) } as const;
const SHORTHANDS = new Set(['grid', 'grid-template']);
const AUTO_REPEAT = new Set(['auto-fill', 'auto-fit']);
const REWRITES = { rejectedFlex: (track: string) => `minmax(0, ${track})`, rejectedAutoRepeat: (minimum: string) => `min(100%, ${minimum})` } as const;
const SUBSTITUTIONS = new Set(['var', 'env', 'attr']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternatives = (fn: FunctionNode): readonly (readonly ComponentValue[])[] =>
    Match.value(fn.getName().toLowerCase()).pipe(
        Match.when('if', () => Value.branches(fn).map(({ value }) => value)),
        Match.when(
            (name) => SUBSTITUTIONS.has(name),
            () => {
                const comma = fn.value.findIndex((node) => isTokenNode(node) && isTokenComma(node.value));
                return comma === -1 ? [] : [fn.value.slice(comma + 1)];
            },
        ),
        Match.orElse(Array.empty<ComponentValue[]>),
    );

const inspectCall = Match.fn((track: FunctionNode, _result: PostcssResult, _repeat: boolean) => track.getName().toLowerCase()).pipe(
    Match.withReturnType<readonly Track[]>(),
    Match.when('repeat', (_name, fn, result) => {
        const [count = [], list = []] = Value.args(fn);
        return tracks(
            list,
            result,
            Option.exists(Array.head(Value.significant(count)), (node) => Option.exists(Value.ident(node), (ident) => AUTO_REPEAT.has(ident))),
        );
    }),
    Match.when('minmax', (_name, fn, result, autoRepeat) => (autoRepeat ? autoMinimum(fn, Value.significant(Value.args(fn)[0] ?? []), result) : [])),
    Match.orElse((_name, fn, result, autoRepeat) => alternatives(fn).flatMap((value) => tracks(value, result, autoRepeat))),
);

const autoMinimum = (track: ComponentValue | undefined, minimum: readonly ComponentValue[], result: PostcssResult): readonly Track[] => {
    const [floor] = minimum;
    const resolved = floor !== undefined && isFunctionNode(floor) && Value.isMath(floor) ? Value.significant(Value.parse(calc(floor.toString()))) : minimum;
    const [length] = resolved;
    const isLength = resolved.length === 1 && length !== undefined && isTokenNode(length) && isTokenDimension(length.value) && length.value[4].value > 0 && Value.matches(result, 'length', resolved);
    return minimum.length === 1 && floor !== undefined
        ? isLength
            ? [{ message: 'rejectedAutoRepeat', track: track ?? floor, floor }]
            : isFunctionNode(floor) ? alternatives(floor).flatMap((branch) => autoMinimum(undefined, Value.significant(branch), result)) : []
        : [];
};

const inspect = Match.fn((track: ComponentValue, _result: PostcssResult, autoRepeat: boolean) => ({ track, autoRepeat })).pipe(
    Match.withReturnType<readonly Track[]>(),
    Match.when({ track: isFunctionNode }, ({ track, autoRepeat }, _track, result) => inspectCall(track, result, autoRepeat)),
    Match.when({ track: isTokenNode, autoRepeat: true }, ({ track }, _track, result) => autoMinimum(track, [track], result)),
    Match.when({ track: isTokenNode }, ({ track }) => (isTokenDimension(track.value) && track.value[4].unit.toLowerCase() === 'fr' && track.value[4].value >= 0 ? [{ message: 'rejectedFlex', track, floor: track }] : [])),
    Match.orElse(() => []),
);

const tracks = (nodes: readonly ComponentValue[], result: PostcssResult, autoRepeat = false): readonly Track[] => nodes.flatMap((node) => inspect(node, result, autoRepeat));

const shorthandTracks = (nodes: readonly ComponentValue[], result: PostcssResult, axes: ReadonlySet<keyof typeof AXES>): readonly Track[] => {
    const slash = nodes.findIndex((node) => isTokenNode(node) && isTokenDelim(node.value) && node.value[4].value === '/');
    return Match.value(slash).pipe(
        Match.withReturnType<readonly Track[]>(),
        Match.when(-1, () => {
            const branches = Match.value(Value.significant(nodes)).pipe(
                Match.when([isFunctionNode], ([only]) => alternatives(only)),
                Match.orElse(Array.empty<readonly ComponentValue[]>),
            );
            return branches.length > 0 ? branches.flatMap((value) => shorthandTracks(value, result, axes)) : tracks(axes.has('rows') ? nodes : [], result);
        }),
        Match.orElse((split) => [...tracks(axes.has('rows') ? nodes.slice(0, split) : [], result), ...tracks(axes.has('columns') ? nodes.slice(split + 1) : [], result)]),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const gridMinmax = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        rejectedFlex: (track: string) => `Unexpected track size "${track}" outside minmax(). Use "minmax(0, ${track})" to prevent intrinsic min-content overflow`,
        rejectedAutoRepeat: (track: string) => `Unexpected fixed minimum in "${track}" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow`,
    },
    options: {
        axes: Schema.Literals(Struct.keys(AXES)).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(Struct.keys(AXES)))),
        ignoreSelectors: LintRule.Patterns,
    },
    check: ({ sheet, options, result }) => {
        const axes = new Set(options.axes);
        return sheet.declarations.flatMap((decl) => {
            const property = decl.prop.toLowerCase();
            const inspected = Match.value(property).pipe(
                Match.when(
                    (name) => SHORTHANDS.has(name),
                    () => shorthandTracks(Value.of(decl), result, axes),
                ),
                Match.when(
                    (name) => axes.values().some((axis) => AXES[axis].has(name)),
                    () => tracks(Value.of(decl), result),
                ),
                Match.orElse(() => []),
            );
            return inspected.length === 0 || Option.exists(Sheet.owner(decl), (rule) => options.ignoreSelectors(rule.selector) || options.ignoreSelectors(Selector.canonical(rule)))
                ? []
                : inspected.map(({ message, track, floor }) => {
                      const value = Value.parsed(decl);
                      return {
                          node: decl,
                          message,
                          args: [track.toString()] as const,
                          span: value.at(Value.span(track)),
                          fix: value.fix({ ...Value.span(floor), text: REWRITES[message](floor.toString()) }),
                      };
                  });
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { gridMinmax };
