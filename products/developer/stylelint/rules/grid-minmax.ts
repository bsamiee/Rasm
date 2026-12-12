import { type ComponentValue, type FunctionNode, isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenDelim, isTokenDimension, isTokenIdent, isTokenOpenSquare } from '@csstools/css-tokenizer';
import { Array, Match, Schema } from 'effect';
import { Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [TYPES] ---------------------------------------------------------------------------

type TrackSpan = {
    readonly text: string;
    readonly start: number;
    readonly end: number;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLUMN_PROPS = new Set(['grid-template-columns', 'grid-auto-columns']);
const ROW_PROPS = new Set(['grid-template-rows', 'grid-auto-rows']);
const SHORTHAND_PROPS = new Set(['grid-template', 'grid']);
const BOUNDED_TRACK_FN = /^(?:minmax|fit-content)$/iu;
const AUTO_REPEAT_KEYWORD = /^auto-(?:fill|fit)$/iu;
const RELATIVE_SAFE_UNIT = /^(?:%|fr)$/iu;
const SKIP_VALUE = /^(?:none|subgrid|masonry)$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectLooseFlex = (nodes: readonly ComponentValue[]): readonly TrackSpan[] =>
    nodes.flatMap((node) =>
        Values.matchNode(node, {
            onFunction: (fn) =>
                Match.value(fn.getName().toLowerCase()).pipe(
                    Match.when((name) => BOUNDED_TRACK_FN.test(name), Array.empty<TrackSpan>),
                    Match.when('if', () => Values.ifClauses(fn).flatMap(({ value }) => collectLooseFlex(value))),
                    Match.orElse(() => collectLooseFlex(fn.value)),
                ),
            onBlock: (block) => (isTokenOpenSquare(block.startToken) ? [] : collectLooseFlex(block.value)),
            onToken: (token) => (isTokenDimension(token.value) && /^fr$/iu.test(token.value[4].unit) ? [{ text: token.value[1], start: token.value[2], end: token.value[3] + 1 }] : []),
            onOther: Array.empty<TrackSpan>,
        }),
    );

const findUnboundedAutoRepeat = (nodes: readonly ComponentValue[]): readonly TrackSpan[] =>
    Values.collect(nodes, (node) =>
        Values.matchNode(node, {
            onFunction: (fn) => {
                const lower = fn.getName().toLowerCase();
                const [countArg, trackArg] = lower === 'repeat' ? Values.args(fn) : [];
                const isAutoRepeat = (countArg ?? []).some((item) => isTokenNode(item) && isTokenIdent(item.value) && AUTO_REPEAT_KEYWORD.test(item.value[4].value));
                const badMinmax =
                    isAutoRepeat && trackArg !== undefined
                        ? trackArg.filter((item): item is FunctionNode => {
                              const [minArg, maxArg] = isFunctionNode(item) && /^minmax$/iu.test(item.getName()) ? Values.args(item) : [];
                              const significant = (minArg ?? []).filter((part) => !isWhiteSpaceOrCommentNode(part));
                              const [only] = significant;
                              const hasFixedMin = significant.length === 1 && only !== undefined && isTokenNode(only) && isTokenDimension(only.value) && only.value[4].value > 0 && !RELATIVE_SAFE_UNIT.test(only.value[4].unit);
                              return hasFixedMin && (maxArg ?? []).some((part) => isTokenNode(part) && isTokenDimension(part.value) && /^fr$/iu.test(part.value[4].unit));
                          })
                        : [];
                const emitted = lower === 'if' ? Values.ifClauses(fn).flatMap(({ value }) => findUnboundedAutoRepeat(value)) : badMinmax.map((minmaxFn) => ({ text: minmaxFn.toString(), ...Values.span(minmaxFn) }));
                return lower === 'if' || badMinmax.length > 0 ? { emit: emitted, recurse: false } : {};
            },
            onOther: () => ({}),
        }),
    );

const activeTrackSlices = (prop: string, parsed: readonly ComponentValue[], axes: ReadonlySet<'columns' | 'rows'>): readonly ComponentValue[] => {
    const slashIndex = SHORTHAND_PROPS.has(prop) ? parsed.findIndex((item) => isTokenNode(item) && isTokenDelim(item.value) && item.value[4].value === '/') : -1;
    const rowSlice = slashIndex === -1 ? parsed : parsed.slice(0, slashIndex);
    const colSlice = slashIndex === -1 ? [] : parsed.slice(slashIndex + 1);
    return SHORTHAND_PROPS.has(prop) ? [...(axes.has('rows') ? rowSlice : []), ...(axes.has('columns') ? colSlice : [])] : parsed;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const gridMinmax = defineRule({
    name: 'rasm/grid-minmax',
    messages: {
        rejectedFlex: (track: string) => `Unexpected track size "${track}" outside minmax(). Use "minmax(0, ${track})" to prevent intrinsic min-content overflow`,
        rejectedAutoRepeat: (track: string) => `Unexpected fixed minimum in "${track}" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/minmax', fixable: true },
    primary: Schema.Literal(true),
    secondary: {
        axes: Schema.Literals(['columns', 'rows']).pipe(Schema.Array, Schema.optionalKey),
        ignoreSelectors: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => ({
        axes: new Set(secondary.axes ?? (['columns', 'rows'] as const)),
        ignoreSelector: Values.compileMatcher(secondary.ignoreSelectors ?? []),
    }),
    check: ({ root, config }) =>
        Sheet.index(root).declarations.flatMap((declaration) => {
            const lower = declaration.prop.toLowerCase();
            const relevantProp = (config.axes.has('columns') && COLUMN_PROPS.has(lower)) || (config.axes.has('rows') && ROW_PROPS.has(lower)) || (config.axes.size > 0 && SHORTHAND_PROPS.has(lower));
            const ignored = declaration.parent instanceof Rule && config.ignoreSelector(declaration.parent.selector);
            const active = relevantProp && !ignored && /fr/iu.test(declaration.value) && !SKIP_VALUE.test(declaration.value.trim());
            const sliced = active ? activeTrackSlices(lower, Values.parseDecl(declaration), config.axes) : [];
            const offset = active ? Values.declarationOffset(declaration) : 0;
            const looseTracks = collectLooseFlex(sliced);
            const flexFindings = looseTracks.map((track, trackIndex) => ({
                node: declaration,
                message: 'rejectedFlex' as const,
                args: [track.text] as const,
                span: { start: offset + track.start, end: offset + track.end },
                fix: {
                    apply: () => {
                        const currentTracks = collectLooseFlex(activeTrackSlices(lower, Values.parse(declaration.value), config.axes));
                        Array.fromNullishOr(currentTracks[trackIndex - (looseTracks.length - currentTracks.length)]).forEach((hit) => {
                            declaration.assign({ value: `${declaration.value.slice(0, hit.start)}minmax(0, ${hit.text})${declaration.value.slice(hit.end)}` });
                        });
                    },
                    node: declaration,
                },
            }));
            const autoRepeatFindings = findUnboundedAutoRepeat(sliced).map((track) => ({
                node: declaration,
                message: 'rejectedAutoRepeat' as const,
                args: [track.text] as const,
                span: { start: offset + track.start, end: offset + track.end },
            }));
            return Array.appendAll(flexFindings, autoRepeatFindings);
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { gridMinmax };
