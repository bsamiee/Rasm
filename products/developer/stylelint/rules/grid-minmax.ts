import { type ComponentValue, isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenDelim, isTokenDimension, isTokenIdent, isTokenOpenSquare } from '@csstools/css-tokenizer';
import { Schema } from 'effect';
import { Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [TYPES] ---------------------------------------------------------------------------

type TrackSpan = { readonly text: string; readonly start: number; readonly end: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const AXIS_PROPS = { columns: new Set(['grid-template-columns', 'grid-auto-columns']), rows: new Set(['grid-template-rows', 'grid-auto-rows']) } as const;
const SHORTHAND_PROPS = new Set(['grid-template', 'grid']);
const BOUNDED_TRACK_FN = /^(?:minmax|fit-content)$/iu;
const AUTO_REPEAT_KEYWORD = /^auto-(?:fill|fit)$/iu;
const RELATIVE_SAFE_UNIT = /^(?:%|fr)$/iu;
const SKIP_VALUE = /^(?:none|subgrid|masonry)$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFrDimension = (node: ComponentValue): boolean => isTokenNode(node) && isTokenDimension(node.value) && /^fr$/iu.test(node.value[4].unit);

const collectLooseFlex = (nodes: readonly ComponentValue[]): readonly TrackSpan[] =>
    Values.collect(nodes, (node) =>
        Values.matchNode(node, {
            onFunction: (fn) => (/^if$/iu.test(fn.getName()) ? { emit: Values.ifClauses(fn).flatMap(({ value }) => collectLooseFlex(value)), recurse: false } : { recurse: !BOUNDED_TRACK_FN.test(fn.getName()) }),
            onBlock: (block) => ({ recurse: !isTokenOpenSquare(block.startToken) }),
            onToken: (token) => (isFrDimension(token) ? { emit: [{ text: token.value[1], ...Values.span(token) }], recurse: false } : {}),
            onOther: () => ({}),
        }),
    );

const findUnboundedAutoRepeat = (nodes: readonly ComponentValue[]): readonly TrackSpan[] =>
    Values.collect(nodes, (node) =>
        Values.matchNode(node, {
            onFunction: (fn) => {
                const lower = fn.getName().toLowerCase();
                const [countArg, trackArg] = lower === 'repeat' ? Values.args(fn) : [];
                const isAutoRepeat = (countArg ?? []).some((item) => isTokenNode(item) && isTokenIdent(item.value) && AUTO_REPEAT_KEYWORD.test(item.value[4].value));
                const badMinmax = (isAutoRepeat ? (trackArg ?? []) : []).filter((item) => {
                    const [minArg, maxArg] = isFunctionNode(item) && /^minmax$/iu.test(item.getName()) ? Values.args(item) : [];
                    const significant = (minArg ?? []).filter((part) => !isWhiteSpaceOrCommentNode(part));
                    const [only] = significant;
                    return significant.length === 1 && only !== undefined && isTokenNode(only) && isTokenDimension(only.value) && only.value[4].value > 0 && !RELATIVE_SAFE_UNIT.test(only.value[4].unit) && (maxArg ?? []).some(isFrDimension);
                });
                const emitted = lower === 'if' ? Values.ifClauses(fn).flatMap(({ value }) => findUnboundedAutoRepeat(value)) : badMinmax.map((minmaxFn) => ({ text: minmaxFn.toString(), ...Values.span(minmaxFn) }));
                return lower === 'if' || badMinmax.length > 0 ? { emit: emitted, recurse: false } : {};
            },
            onOther: () => ({}),
        }),
    );

const activeTrackSlices = (prop: string, parsed: readonly ComponentValue[], axes: ReadonlySet<'columns' | 'rows'>): readonly ComponentValue[] => {
    const slashIndex = SHORTHAND_PROPS.has(prop) ? parsed.findIndex((item) => isTokenNode(item) && isTokenDelim(item.value) && item.value[4].value === '/') : -1;
    const sliced = [...(axes.has('rows') ? parsed.slice(0, slashIndex === -1 ? undefined : slashIndex) : []), ...(axes.has('columns') && slashIndex !== -1 ? parsed.slice(slashIndex + 1) : [])];
    return SHORTHAND_PROPS.has(prop) ? sliced : parsed;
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
    secondary: { axes: Schema.Literals(['columns', 'rows']).pipe(Schema.Array, Schema.optionalKey), ignoreSelectors: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey) },
    prepare: (_primary, secondary) => ({ axes: new Set(secondary.axes ?? (['columns', 'rows'] as const)), ignoreSelector: Values.compileMatcher(secondary.ignoreSelectors ?? []) }),
    check: ({ root, config }) =>
        Sheet.index(root).declarations.flatMap((declaration) => {
            const lower = declaration.prop.toLowerCase();
            const relevantProp = (['columns', 'rows'] as const).some((axis) => config.axes.has(axis) && AXIS_PROPS[axis].has(lower)) || (config.axes.size > 0 && SHORTHAND_PROPS.has(lower));
            const active = relevantProp && !(declaration.parent instanceof Rule && config.ignoreSelector(declaration.parent.selector)) && /fr/iu.test(declaration.value) && !SKIP_VALUE.test(declaration.value.trim());
            const sliced = active ? activeTrackSlices(lower, Values.parseDecl(declaration), config.axes) : [];
            const offset = active ? Values.declarationOffset(declaration) : 0;
            const looseTracks = collectLooseFlex(sliced);
            return [
                ...looseTracks.map((track, trackIndex) => ({
                    node: declaration,
                    message: 'rejectedFlex' as const,
                    args: [track.text] as const,
                    span: { start: offset + track.start, end: offset + track.end },
                    fix: {
                        apply: () => {
                            const currentTracks = collectLooseFlex(activeTrackSlices(lower, Values.parse(declaration.value), config.axes));
                            const hit = currentTracks[trackIndex - (looseTracks.length - currentTracks.length)];
                            if (hit !== undefined) {
                                declaration.assign({ value: `${declaration.value.slice(0, hit.start)}minmax(0, ${hit.text})${declaration.value.slice(hit.end)}` });
                            }
                        },
                    },
                })),
                ...findUnboundedAutoRepeat(sliced).map((track) => ({ node: declaration, message: 'rejectedAutoRepeat' as const, args: [track.text] as const, span: { start: offset + track.start, end: offset + track.end } })),
            ];
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { gridMinmax };
