import type { OpenTuiHost } from '@effect/ui-opentui';
import { type BaseRenderable, BoxRenderable, InputRenderable, type MouseEvent, type OptimizedBuffer, type RenderContext, Renderable, RenderableEvents, type TextOptions, TextRenderable } from '@opentui/core';
import { Number } from 'effect';
import type { AtomRegistry } from 'effect/reactivity';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

class PressableBox extends BoxRenderable {
    clicks = false;

    through = false;

    #pressed: Pick<MouseEvent, 'button' | 'x' | 'y'> | undefined;

    #holds(node: BaseRenderable | null | undefined): boolean {
        return node === this || (node !== null && node !== undefined && this.#holds(node.parent));
    }

    override processMouseEvent(event: MouseEvent): void {
        const { button, isDragging = false, type, x, y } = event;
        const pressed = this.#pressed;
        const released = type === 'up' ? undefined : pressed;
        const clicked = type === 'up' && pressed?.button === 0 && button === 0 && (!isDragging || (pressed.x === x && pressed.y === y)) && this.#holds(Renderable.renderablesByNumber.get(this.ctx.nativeScene.hitTest(x, y)));
        const beneath = this.through ? Renderable.renderablesByNumber.get(this.ctx.nativeScene.hitTest(x, y, this.num)) : undefined;
        this.#pressed = type === 'down' ? { button, x, y } : released;
        beneath?.processMouseEvent(event);
        const handle = this.clicks && type === 'up' && !clicked ? this.parent?.processMouseEvent.bind(this.parent) : super.processMouseEvent.bind(this);
        handle?.(event);
    }
}

class MaskedInput extends InputRenderable {
    mask: string | undefined;

    override getSelectedText(): string {
        return this.mask === undefined ? super.getSelectedText() : '';
    }

    protected override renderSelf(buffer: OptimizedBuffer): void {
        const { width, offsetX } = this.editorView.getViewport();
        const cells = Number.clamp(this.lineInfo.lineWidthColsMax - offsetX, { minimum: 0, maximum: width });
        super.renderSelf(buffer);
        buffer.drawText((this.mask ?? '').repeat(cells), this.x, this.y, this.textColor, this.backgroundColor);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderables = (registry: AtomRegistry.AtomRegistry): NonNullable<OpenTuiHost.MakeHostOptions['renderables']> => ({
    box: PressableBox,
    input: MaskedInput,
    text: class ThemedText extends TextRenderable {
        constructor(context: RenderContext, options: TextOptions) {
            super(context, options);
            const follow = (theme: TuiTheme) => {
                this.fg = theme.color('neutral-text');
            };
            this.once(RenderableEvents.DESTROYED, options.fg === undefined ? registry.subscribe(TuiTheme.shared.atom, follow, { immediate: true }) : () => undefined);
        }
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { renderables };
