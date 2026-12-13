import { type ComponentValue, type FunctionNode, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenDelim, isTokenDimension, isTokenOpenSquare } from '@csstools/css-tokenizer';
import { Array, Effect, Filter, Option, Predicate, pipe, Record, Schema, Struct } from 'effect';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Track = { readonly message: keyof typeof REWRITES; readonly track: ComponentValue; readonly floor: ComponentValue };
type Step = ReturnType<Parameters<typeof Value.collect<Track>>[1]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const AXES = { columns: new Set(['grid-template-columns', 'grid-auto-columns']), rows: new Set(['grid-template-rows', 'grid-auto-rows']) } as const;
const SHORTHANDS = new Set(['grid', 'grid-template']);
const AUTO_REPEAT = new Set(['auto-fill', 'auto-fit']);
const REWRITES = { rejectedFlex: (track: string) => `minmax(0, ${track})`, rejectedAutoRepeat: (minimum: string) => `min(100%, ${minimum})` } as const;
const SKIP = { recurse: false } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFlex = (token: CSSToken): boolean => isTokenDimension(token) && token[4].unit.toLowerCase() === 'fr';

const TRACK_FUNCTIONS: Record.ReadonlyRecord<string, (fn: FunctionNode) => Step> = {
    if: (fn) => ({ emit: Value.branches(fn).flatMap(({ value }) => tracks(value)), recurse: false }),
    minmax: () => SKIP,
    'fit-content': () => SKIP,
    repeat: (fn) =>
        pipe(Value.args(fn), ([count = [], list = []]) =>
            count.some((node) => Option.exists(Value.ident(node), (ident) => AUTO_REPEAT.has(ident)))
                ? {
                      emit: Array.filterMap(
                          Value.significant(list),
                          Filter.fromPredicateOption((track: ComponentValue) =>
                              (Value.isCall('minmax')(track)
                                  ? Array.head(Value.args(track)).pipe(
                                        Option.map(Value.significant),
                                        Option.filter((nodes) => nodes.length === 1),
                                        Option.flatMap(Array.head),
                                    )
                                  : Option.liftPredicate(track, Predicate.not(isFunctionNode))
                              ).pipe(
                                  Option.filter((floor) => isTokenNode(floor) && isTokenDimension(floor.value) && floor.value[4].value > 0 && !isFlex(floor.value)),
                                  Option.map((floor) => ({ message: 'rejectedAutoRepeat' as const, track, floor })),
                              ),
                          ),
                      ),
                      recurse: false,
                  }
                : {},
        ),
};

const tracks = (nodes: readonly ComponentValue[]): readonly Track[] =>
    Value.collect(nodes, (node) =>
        Value.match<Step>(node, {
            onFunction: (fn) => TRACK_FUNCTIONS[fn.getName().toLowerCase()]?.(fn) ?? {},
            onBlock: (block) => (isTokenOpenSquare(block.startToken) ? SKIP : {}),
            onToken: (token) => (isFlex(token.value) ? { emit: [{ message: 'rejectedFlex', track: token, floor: token }], recurse: false } : {}),
            onOther: () => ({}),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const gridMinmax = LintRule.make({
    name: 'grid-minmax',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/minmax',
    fixable: true,
    messages: {
        rejectedFlex: (track: string) => `Unexpected track size "${track}" outside minmax(). Use "minmax(0, ${track})" to prevent intrinsic min-content overflow`,
        rejectedAutoRepeat: (track: string) => `Unexpected fixed minimum in "${track}" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow`,
    },
    options: {
        axes: Schema.Literals(Struct.keys(AXES)).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(Struct.keys(AXES)))),
        ignoreSelectors: LintRule.Patterns,
    },
    compile: ({ axes, ignoreSelectors }) => ({ axes: Array.dedupe(axes), ignoreSelectors }),
    check: ({ sheet, options }) =>
        sheet.declarations.flatMap((decl) =>
            pipe(
                decl.prop.toLowerCase(),
                (prop): Record.ReadonlyRecord<keyof typeof AXES, readonly ComponentValue[]> =>
                    SHORTHANDS.has(prop)
                        ? Option.match(
                              Array.findFirstIndex(Value.of(decl), (node) => isTokenNode(node) && isTokenDelim(node.value) && node.value[4].value === '/'),
                              { onNone: () => ({ rows: Value.of(decl), columns: [] }), onSome: (slash) => ({ rows: Value.of(decl).slice(0, slash), columns: Value.of(decl).slice(slash + 1) }) },
                          )
                        : Record.map(AXES, (props) => (props.has(prop) ? Value.of(decl) : [])),
                (parts) =>
                    Array.match(tracks(options.axes.flatMap((axis) => parts[axis])), {
                        onEmpty: Array.empty,
                        onNonEmpty: (found) =>
                            Option.exists(Sheet.owner(decl), (rule) => options.ignoreSelectors(rule.selector) || options.ignoreSelectors(Selector.canonical(rule)))
                                ? []
                                : found.map(({ message, track, floor }) => ({
                                      node: decl,
                                      message,
                                      args: [track.toString()] as const,
                                      span: Value.at(decl, Value.span(track)),
                                      fix: Value.fix(decl, Value.span(floor), REWRITES[message](floor.toString())),
                                  })),
                    }),
            ),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { gridMinmax };
