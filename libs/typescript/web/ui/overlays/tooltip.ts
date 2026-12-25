import { track } from '@rasm/web-interaction/track';
import { Array, Option, Predicate, Schema, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Positioning, Tooltip, TooltipProps } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { DisplayShortcut } from '#/display/shortcut';
import { popup } from '#/popup';

// --- [VALUES] --------------------------------------------------------------------------

const controlSelector = `a[href], button, summary, ${['button', 'link', 'tab', 'switch', 'checkbox', 'radio', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'option'].map((role) => `[role='${role}']`).join(', ')}`;

// --- [TYPES] ---------------------------------------------------------------------------

type Keys = Parameters<typeof DisplayShortcut>[1]['keys'];

const isKeys = (value: unknown): value is Keys => Predicate.isString(value);

const Hint = Schema.Struct({ texts: Schema.Array(Schema.String), keys: Schema.optionalKey(Schema.declare(isKeys)), anchor: Positioning.Rect });

const Message = UiSchema.TaggedEnum({ ChangedHint: { hint: Schema.NullOr(Hint) } });

interface Target {
    readonly element: Element | undefined;
    readonly phase: 'waiting' | 'pressing' | 'long-press' | 'open' | 'cooldown' | 'dismissed';
}

interface TriggerOptions<Msg, R> extends Pick<(typeof TooltipProps)['Type'], 'side' | 'align'> {
    readonly key?: string | undefined;
    readonly text: string;
    readonly shortcut?: Keys | undefined;
    readonly trigger: Html.Element<Msg, R, Html.EventsOf<'button'>, HTMLButtonElement, 'button'> | Html.Element<Msg, R, Html.EventsOf<'a'>, HTMLAnchorElement, 'a'>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const DecoratedTooltip = decorate(Tooltip);

const StatefulTooltip = decorate(popup(Tooltip, TooltipProps.mapFields(Struct.assign(popup.fields))));

const isElement = (target: EventTarget | null): target is Element => target !== null && 'closest' in target;

const isTruncated = (element: Element): boolean => {
    const { textOverflow, webkitLineClamp } = getComputedStyle(element);
    return (textOverflow !== 'clip' && element.scrollWidth > element.clientWidth) || (webkitLineClamp !== 'none' && element.scrollHeight > element.clientHeight);
};

const readVisibleText = (element: Element): string => {
    const texts = element.ownerDocument.createNodeIterator(element, NodeFilter.SHOW_TEXT, (node) => (node.parentElement?.closest(`[data-visually-hidden]:not([data-visually-hidden='focusable'])`) === null ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT));
    return Array.unfold(texts, (treeWalker) => Option.map(Option.fromNullishOr(treeWalker.nextNode()), (node) => [node.textContent ?? '', treeWalker] as const)).join('');
};

const readHint = (element: Element): (typeof Hint)['Type'] | null => {
    const truncatedElement = [element, ...element.querySelectorAll('*')].find(isTruncated);
    const visibleText = truncatedElement === undefined ? readVisibleText(element) : '';
    const candidates = element.matches(controlSelector) ? [element.getAttribute('aria-label') ?? element.textContent, element.getAttribute('aria-description')] : [truncatedElement?.textContent];
    const texts = Array.dedupe(candidates.filter(Predicate.isNotNullish).map((text) => text.trim())).filter((text) => text !== '' && !visibleText.includes(text));
    const keys = element.getAttribute('aria-keyshortcuts')?.split(' ')[0];
    const { x, y, width, height } = element.getBoundingClientRect();
    return texts.length === 0 && keys === undefined ? null : { texts, ...(isKeys(keys) && { keys }), anchor: { x, y, width, height } };
};

const findDescribedElement = (event: Event): Element | undefined => {
    const path = event.composedPath().filter(isElement);
    const element = path.find((candidate) => candidate.matches(controlSelector)) ?? path.find(isTruncated);
    return element?.closest("[part~='Tooltip-trigger'], [aria-expanded='true'], [data-popup-open]") === null ? element : undefined;
};

const TrackHint = Mount.makeStream('TooltipTrackHint', { args: { delay: Schema.Finite } }, (node: HTMLElement, args, changes) => {
    const open = (element: Element, phase: 'open' | 'long-press' = 'open') => {
        const hint = readHint(element);
        return { state: { element, phase: hint === null ? 'waiting' : phase }, emit: [hint] } as const;
    };
    const close = ({ phase }: Target, delay: number, next?: Target) => (phase === 'open' || phase === 'long-press' ? { state: next ?? { element: undefined, phase: 'cooldown' as const }, emit: [null], after: delay } : { state: next ?? { element: undefined, phase: 'waiting' as const } });
    const isInsideTooltip = (event: Event) => event.composedPath().includes(node);
    return track<{ readonly delay: number }, Target, (typeof Hint)['Type'] | null>(
        {
            initial: { element: undefined, phase: 'waiting' },
            listeners: [
                [
                    node.ownerDocument,
                    {
                        pointerover: (current, event, { delay }) => {
                            const element = findDescribedElement(event);
                            const enter = (next: Element) => (current.phase === 'open' || current.phase === 'cooldown' ? open(next) : { state: { element: next, phase: 'waiting' as const }, after: delay });
                            return event.pointerType === 'touch' || element === current.element || isInsideTooltip(event) ? undefined : UndefinedOr.match(element, { onUndefined: () => close(current, delay), onDefined: enter });
                        },
                        pointerdown: (current, event, { delay }) => {
                            const element = event.pointerType === 'touch' ? findDescribedElement(event) : undefined;
                            const press = (next: Element) => (next.getAttribute('aria-disabled') === 'true' ? open(next) : { ...close(current, delay, { element: next, phase: 'pressing' }), after: delay });
                            return isInsideTooltip(event) ? undefined : UndefinedOr.match(element, { onUndefined: () => close(current, delay, { element: current.element, phase: 'dismissed' }), onDefined: press });
                        },
                        pointerup: (current, _, { delay }) => (current.phase === 'pressing' ? close(current, delay) : undefined),
                        pointercancel: (current, _, { delay }) => (current.phase === 'pressing' ? close(current, delay) : undefined),
                        click: (current) => (current.phase === 'long-press' ? { state: { ...current, phase: 'open' }, consume: true } : undefined),
                        focusin: (current, event) => {
                            const element = findDescribedElement(event);
                            return element === undefined || element === current.element || !element.matches(':focus-visible') ? undefined : open(element);
                        },
                        focusout: (current, _, { delay }) => (current.phase === 'open' ? close(current, delay) : undefined),
                        keydown: (current, { key }, { delay }) => (['Escape', 'Enter', ' '].includes(key) ? close(current, delay, { element: current.element, phase: 'dismissed' }) : undefined),
                        scroll: (current, { target }, { delay }) => (current.element !== undefined && (!isElement(target) || target.contains(current.element)) ? close(current, delay) : undefined),
                    },
                    { capture: true },
                ],
            ],
            onElapsed: ({ element, phase }) => {
                const openByPhase: Partial<Record<Target['phase'], (next: Element) => ReturnType<typeof open>>> = { waiting: open, pressing: (next) => open(next, 'long-press') };
                return element === undefined ? { state: { element, phase: 'waiting' } } : openByPhase[phase]?.(element);
            },
            onFlush: (current, { delay }) => (current.element?.isConnected === false ? close(current, delay) : undefined),
        },
        args,
        changes,
    );
});

const TooltipRoot = Html.component({ name: 'TooltipRoot', props: Schema.Struct({ delay: Schema.optional(Schema.Finite) }), model: Schema.Struct({ open: Schema.Boolean, hint: Schema.NullOr(Hint) }), message: Message, restore: false }).make({
    init: () => ({ open: false, hint: null }),
    update: { ChangedHint: ($, { hint }) => $.set({ open: hint !== null, hint: hint ?? $.model.hint }) },
    view: (h, { open, hint }) =>
        DecoratedTooltip(h, {
            props: { open, positionMethod: 'fixed', ...(hint !== null && { anchor: hint.anchor }) },
            onEmit: { RequestedOpen: () => undefined, RequestedClose: () => Message.ChangedHint({ hint: null }) },
            view: (tooltip) =>
                tooltip
                    .positioner(h.div)
                    .attr('role', 'none')
                    .onMount(TrackHint({ delay: h.props.delay ?? 600 }).pipe(Mount.map((nextHint) => Message.ChangedHint({ hint: nextHint }))))
                    .children(
                        tooltip.popup(h.div.attr('aria-hidden', 'true')).children(
                            hint?.texts.map((text, index) => h.span.key(`${index}`).children(text)),
                            hint?.keys === undefined ? undefined : DisplayShortcut(h, { keys: hint.keys }),
                        ),
                    ),
        }),
});

const drawTooltip = <Msg, R>(h: Html.H<Msg>, { key, text, shortcut, trigger, ...position }: TriggerOptions<Msg, R>) =>
    StatefulTooltip(h, {
        ...(key !== undefined && { key }),
        props: { ...position, describesTrigger: shortcut !== undefined || trigger.elementAttrs['aria-label'] !== text },
        onEmit: { RequestedOpen: () => undefined, RequestedClose: () => undefined },
        view: (tooltip) => h.span.style({ display: 'contents' }).children(tooltip.trigger(trigger), tooltip.positioner(h.div).children(tooltip.popup(h.div).children(h.span.children(text), shortcut === undefined ? undefined : DisplayShortcut(h, { keys: shortcut })))),
    });

function OverlayTooltip<Msg, R = never>(h: Html.H<Msg>, options: TriggerOptions<Msg, R>): ReturnType<typeof drawTooltip<Msg, R>>;
function OverlayTooltip<Msg>(h: Html.H<Msg>, options: { readonly delay?: number | undefined }): ReturnType<typeof drawTooltip<Msg, never>>;
function OverlayTooltip<Msg, R>(h: Html.H<Msg>, options: TriggerOptions<Msg, R> | { readonly delay?: number | undefined }) {
    return 'text' in options ? drawTooltip(h, options) : TooltipRoot(h, { props: options });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { OverlayTooltip };
