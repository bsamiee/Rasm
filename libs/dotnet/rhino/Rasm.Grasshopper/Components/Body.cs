using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Primitives;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.UI;
using Rasm.Rhino;

namespace Rasm.Grasshopper.Components;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BodyAttributes : ComponentAttributes, IResizableAttributes, ICursorAwareAttributes {

    // --- [STATE]

    private const string SizeKey = "Attr.Size";
    private const string Host = "Grasshopper2.Doc.Attributes.ModularComponentAttributes, Grasshopper2";
    private readonly ModularComponent component;
    private readonly Func<SizeF> minimum;
    private readonly Func<SizeF> maximum;
    private readonly Action<Context, Skin, Shade, RectangleF> paint;
    private readonly Option<IResponsive> widget;
    private readonly object modular;

    public BodyAttributes(ModularComponent owner, Func<SizeF> minimum, Func<SizeF> maximum, Action<Context, Skin, Shade, RectangleF> paint, Option<IResponsive> widget) : base(owner) {
        (component, this.minimum, this.maximum, this.paint, this.widget) = (owner, minimum, maximum, paint, widget);
        modular = Create(owner);
        Responder.OnDrag(static () => Editor.Instance?.Canvas, Resized);
        widget.Iter(Forwarded);
    }

    // --- [LAYOUT]

    SizeF IResizableAttributes.Size {
        get => Limited(Owner.CustomValues.Get(SizeKey, new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight)));
        set {
            Owner.CustomValues.Set(SizeKey, Limited(value).Round());
            InvalidateLayout();
        }
    }

    private SizeF Minimum => SizeF.Max(minimum(), new SizeF(0f, (StandardLayout.ParameterMinHeight * int.Max(component.ModularInputs.VisibleCount, component.ModularOutputs.VisibleCount)) - (2f * StandardLayout.IconPadding)));

    private SizeF Maximum => SizeF.Max(Minimum, maximum());

    private SizeF Limited(SizeF size) => SizeF.Max(Minimum, SizeF.Min(size, Maximum));

    private PaddingF Margins => new(ContentBox.Left - Bounds.Left, ContentBox.Top - Bounds.Top, Bounds.Right - ContentBox.Right, Bounds.Bottom - ContentBox.Bottom);

    protected override void LayoutCentralBox(Font font) {
        ContentBox = RectangleF.FromCenter(Pivot, ((IResizableAttributes)this).Size);
        CentralBox = RectangleF.FromCenter(Pivot, ContentBox.Size + new SizeF(2f * StandardLayout.IconPadding, 2f * StandardLayout.IconPadding));
        widget.Iter(held => held.Responder.RegionBoundary = ContentBox);
    }

    protected override void LayoutInputParameters(Font font) {
        LayoutInputParameters(font, component.ModularInputs.VisibleParameters, component.ModularInputs.VisibleCount);
        toSeq(component.ModularInputs.HiddenParameters).Iter(hidden => Optional(hidden.Attributes as InputParameterAttributes).Iter(held => held.AssignBounds(new RectangleF(Pivot, SizeF.Empty))));
    }

    protected override void LayoutOutputParameters(Font font) {
        LayoutOutputParameters(font, component.ModularOutputs.VisibleParameters, component.ModularOutputs.VisibleCount);
        toSeq(component.ModularOutputs.HiddenParameters).Iter(hidden => Optional(hidden.Attributes as OutputParameterAttributes).Iter(held => held.AssignBounds(new RectangleF(Pivot, SizeF.Empty))));
    }

    // --- [DRAWING]

    protected override void DrawContent(Context context, Skin skin, Capsule capsule, Shade shade) => Session.Run(IO.lift(() => paint(context, skin, shade, ContentBox)), unit);

    protected override void DrawForeground(Context context, Skin skin, Capsule capsule, Shade shade) {
        ColourInputCategories(modular, context, capsule, component.ModularInputs);
        ColourOutputCategories(modular, context, capsule, component.ModularOutputs);
        base.DrawForeground(context, skin, capsule, shade);
    }

    protected override void DrawForegroundDecorations(Context context, Skin skin, Capsule capsule, Shade shade) => DrawForegroundDecorations(modular, context, skin, capsule, shade);

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    [return: UnsafeAccessorType(Host)]
    private static extern object Create(ModularComponent component);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void ColourInputCategories([UnsafeAccessorType(Host)] object attributes, Context context, Capsule capsule, ModularList input);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void ColourOutputCategories([UnsafeAccessorType(Host)] object attributes, Context context, Capsule capsule, ModularList output);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void DrawForegroundDecorations([UnsafeAccessorType(Host)] object attributes, Context context, Skin skin, Capsule capsule, Shade shade);

    // --- [RESIZING]

    private Option<CanvasDrag> Resized(PointF point) {
        PaddingF margins = Margins;
        ResizingFrame frame = new(Bounds, Minimum + margins.Size, Maximum + margins.Size, SnappingConstraints.CreateFromDocument(Owner.Document, Owner.InstanceId), SnappingSettings.Current);
        ResizeAction undo = new(Owner);
        return Conversions.Present(frame.Begin(point, Drags.Bands(Minimum, Maximum)), new CanvasDrag(
            location => {
                frame.Continue(location);
                Placed(frame.Resized.Size - margins.Size, RectangleF.Inset(frame.Resized, margins).Center);
            },
            () => Placed(undo.Size, undo.Pivot)) {
            Commit = Some<System.Action>(() => Owner.Document?.Undo.Do(new VerbNoun("Resize", Owner.Nomen.Name), undo)),
        });
    }

    private void Placed(SizeF size, PointF pivot) {
        ((IResizableAttributes)this).Size = size;
        Pivot = pivot;
    }

    Cursor? ICursorAwareAttributes.CursorAt(PointF point) {
        PaddingF margins = Margins;
        return Bounds.Contains(point, 0.5f) ? new ResizingFrame(Bounds, Minimum + margins.Size, Maximum + margins.Size).CursorAt(point, Drags.Bands(Minimum, Maximum)) : null;
    }

    // --- [WIDGET]

    private void Forwarded(IResponsive held) {
        Responses target = held.Responder;
        Responder.MouseDownHook += Inside(target.MouseDown);
        Responder.MouseSingleClickHook += Inside(target.MouseSingleClick);
        Responder.MouseDoubleClickHook += Inside(target.MouseDoubleClick);
        Responder.MouseWheelHook += Inside(target.MouseWheel);
        Responder.MouseOverHook += args => {
            if (ContentBox.Contains(args.ContentLocation))
                target.MouseOver(args);
        };
        Responder.MouseDragHook += target.MouseDrag;
        Responder.MouseUpHook += target.MouseUp;
        Responder.MouseLeaveHook += target.MouseLeave;
        Responder.KeyDownHook += target.KeyDown;
        Responder.KeyUpHook += target.KeyUp;
        Responder.TextInputHook += target.TextInput;
        Responder.RotationHook += target.Rotation;
        Responder.GotFocus += (_, _) => target.HasFocus = true;
        Responder.LostFocus += (_, _) => target.HasFocus = false;

        Func<ResponseMouseArgs, Response> Inside(Func<ResponseMouseArgs, Response> forward) =>
            args => ContentBox.Contains(args.ContentLocation) ? forward(args) : Response.Ignored;
    }
}
