import { type ComponentValue, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDelim, isTokenDimension } from '@csstools/css-tokenizer';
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

const isMinmax = Value.isCall('minmax');
const isIf = Value.isCall('if');
const isRepeat = Value.isCall('repeat');
const inspect = Match.fn((track: ComponentValue, _result: PostcssResult, _repeat: boolean) => track).pipe(
    Match.withReturnType<readonly Track[]>(),
    Match.when(isIf, (fn, _track, result, autoRepeat) => Value.branches(fn).flatMap(({ value }) => tracks(value, result, autoRepeat))),
    Match.when(isRepeat, (fn, _track, result) => {
        const [count = [], list = []] = Value.args(fn);
        return tracks(list, result, Option.exists(Array.head(Value.significant(count)), (node) => Option.exists(Value.ident(node), (ident) => AUTO_REPEAT.has(ident.toLowerCase()))));
    }),
    Match.when(isFunctionNode, (fn, _track, result, autoRepeat) =>
        SUBSTITUTIONS.has(fn.getName().toLowerCase()) ? tracks(Value.args(fn)[1] ?? [], result, autoRepeat) : autoRepeat && isMinmax(fn) ? autoMinimum(fn, Value.significant(Value.args(fn)[0] ?? []), result) : [],
    ),
    Match.when(isTokenNode, (token, _track, result, autoRepeat) =>
        autoRepeat
            ? autoMinimum(token, [token], result)
            : isTokenDimension(token.value) && token.value[4].unit.toLowerCase() === 'fr' && token.value[4].value >= 0
              ? [{ message: 'rejectedFlex', track: token, floor: token }]
              : [],
    ),
    Match.orElse(Array.empty),
);

const autoMinimum = (track: ComponentValue, minimum: readonly ComponentValue[], result: PostcssResult): readonly Track[] => {
    const [floor] = minimum;
    return minimum.length === 1 && floor !== undefined && isTokenNode(floor) && isTokenDimension(floor.value) && floor.value[4].value > 0 && Value.matches(result, 'length', minimum)
        ? [{ message: 'rejectedAutoRepeat', track, floor }]
        : [];
};

const tracks = (nodes: readonly ComponentValue[], result: PostcssResult, autoRepeat = false): readonly Track[] => nodes.flatMap((node) => inspect(node, result, autoRepeat));

const shorthandTracks = (nodes: readonly ComponentValue[], result: PostcssResult, axes: ReadonlySet<keyof typeof AXES>): readonly Track[] => {
    const slash = nodes.findIndex((node) => isTokenNode(node) && isTokenDelim(node.value) && node.value[4].value === '/');
    const significant = Value.significant(nodes);
    const [only] = significant;
    return slash >= 0
        ? [...(axes.has('rows') ? tracks(nodes.slice(0, slash), result) : []), ...(axes.has('columns') ? tracks(nodes.slice(slash + 1), result) : [])]
        : significant.length === 1 && only !== undefined && isIf(only)
          ? Value.branches(only).flatMap(({ value }) => shorthandTracks(value, result, axes))
          : axes.has('rows')
            ? tracks(nodes, result)
            : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const gridMinmax = LintRule.make({
    name: 'grid-minmax',
    fixable: true,
    messages: {
        rejectedFlex: (track: string) => `Unexpected track size "${track}" outside minmax(). Use "minmax(0, ${track})" to prevent intrinsic min-content overflow`,
        rejectedAutoRepeat: (track: string) => `Unexpected fixed minimum in "${track}" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow`,
    },
    options: {
        axes: Schema.Literals(Struct.keys(AXES)).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(Struct.keys(AXES)))),
        ignoreSelectors: LintRule.Patterns,
    },
    compile: ({ axes, ignoreSelectors }) => ({ axes: new Set(axes), ignoreSelectors }),
    check: ({ sheet, options, result }) =>
        sheet.declarations.flatMap((decl) => {
            const property = decl.prop.toLowerCase();
            const inspected = SHORTHANDS.has(property)
                ? shorthandTracks(Value.of(decl), result, options.axes)
                : options.axes.values().some((axis) => AXES[axis].has(property))
                  ? tracks(Value.of(decl), result)
                  : [];
            return inspected.length === 0 || Option.exists(Sheet.owner(decl), (rule) => options.ignoreSelectors(rule.selector) || options.ignoreSelectors(Selector.canonical(rule)))
                ? []
                : inspected.map(({ message, track, floor }) => ({
                      node: decl,
                      message,
                      args: [track.toString()] as const,
                      span: Value.at(decl, Value.span(track)),
                      fix: Value.fix(decl, Value.span(floor), REWRITES[message](floor.toString())),
                  }));
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { gridMinmax };
