import type { OpenTuiHost } from '@effect/ui-opentui';
import { BoxRenderable, InputRenderable, type MouseEvent, type OptimizedBuffer, type RenderContext, Renderable, RenderableEvents, type TextOptions, TextRenderable } from '@opentui/core';
import { Number, UndefinedOr } from 'effect';
import type { AtomRegistry } from 'effect/reactivity';
import { TuiScreen } from '#/screen';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

class PressableBox extends BoxRenderable {
    clicks = false;

    through = false;

    #pressed: Pick<MouseEvent, 'button' | 'x' | 'y'> | undefined;

    override processMouseEvent(event: MouseEvent): void {
        const { button, isDragging = false, type, x, y } = event;
        const pressed = this.#pressed;
        const isRelease = type === 'up';
        const activePress = isRelease ? undefined : pressed;
        const clicked = isRelease && pressed?.button === 0 && button === 0 && (!isDragging || (pressed.x === x && pressed.y === y)) && UndefinedOr.map(Renderable.renderablesByNumber.get(this.ctx.nativeScene.hitTest(x, y)), TuiScreen.pathToRoot)?.includes(this) === true;
        const beneath = this.through ? Renderable.renderablesByNumber.get(this.ctx.nativeScene.hitTest(x, y, this.num)) : undefined;
        this.#pressed = type === 'down' ? { button, x, y } : activePress;
        beneath?.processMouseEvent(event);
        const handle = this.clicks && isRelease && !clicked ? this.parent?.processMouseEvent.bind(this.parent) : super.processMouseEvent.bind(this);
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
