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
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Components;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BodyAttributes : ComponentAttributes, IResizableAttributes, ICursorAwareAttributes {

    // --- [STATE]

    private const string SizeKey = "Attr.Size";
    private const string Host = "Grasshopper2.Doc.Attributes.ModularComponentAttributes, Grasshopper2";
    private readonly ModularComponent _component;
    private readonly Func<SizeF> _minimum;
    private readonly Func<SizeF> _maximum;
    private readonly Action<Context, Skin, Shade, RectangleF> _paint;
    private readonly Option<IResponsive> _widget;
    private readonly object _modular;

    public BodyAttributes(ModularComponent owner, Func<SizeF> minimum, Func<SizeF> maximum, Action<Context, Skin, Shade, RectangleF> paint, Option<IResponsive> widget) : base(owner) {
        (_component, _minimum, _maximum, _paint, _widget) = (owner, minimum, maximum, paint, widget);
        _modular = Create(owner);
        Responder.OnDrag(static () => Editor.Instance?.Canvas, point => {
            (SizeF low, SizeF high) = Limits();
            PaddingF margins = Margins;
            ResizingFrame frame = new(Bounds, low + margins.Size, high + margins.Size, SnappingConstraints.CreateFromDocument(Owner.Document, Owner.InstanceId), SnappingSettings.Current);
            ResizeAction undo = new(Owner);
            return frame.Begin(point, Drags.Bands(low, high))
                ? new CanvasDrag(location => {
                    frame.Continue(location);
                    Placed(frame.Resized.Size - margins.Size, RectangleF.Inset(frame.Resized, margins).Center);
                }, () => Placed(undo.Size, undo.Pivot)) {
                    Commit = Some(() => Owner.Document?.Undo.Do(new VerbNoun("Resize", Owner.Nomen.Name), undo)),
                }
                : None;
        });
        widget.Iter(held => {
            Responses target = held.Responder;
            Responder.MouseDownHook += Inside(target.MouseDown);
            Responder.MouseSingleClickHook += Inside(target.MouseSingleClick);
            Responder.MouseDoubleClickHook += Inside(target.MouseDoubleClick);
            Responder.MouseWheelHook += Inside(target.MouseWheel);
            Responder.MouseOverHook += args => Conversions.Present(ContentBox.Contains(args.ContentLocation), args).Iter(target.MouseOver);
            Responder.MouseDragHook += target.MouseDrag;
            Responder.MouseUpHook += target.MouseUp;
            Responder.MouseLeaveHook += target.MouseLeave;
            Responder.KeyDownHook += target.KeyDown;
            Responder.KeyUpHook += target.KeyUp;
            Responder.TextInputHook += target.TextInput;
            Responder.RotationHook += target.Rotation;
            Responder.GotFocus += (_, _) => target.HasFocus = true;
            Responder.LostFocus += (_, _) => target.HasFocus = false;

            Func<ResponseMouseArgs, Response> Inside(Func<ResponseMouseArgs, Response> forward)
                => args => ContentBox.Contains(args.ContentLocation) ? forward(args) : Response.Ignored;
        });
    }

    // --- [LAYOUT]

    SizeF IResizableAttributes.Size {
        get => Limited(Owner.CustomValues.Get(SizeKey, new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight)));
        set {
            Owner.CustomValues.Set(SizeKey, Limited(value).Round());
            InvalidateLayout();
        }
    }

    private (SizeF Minimum, SizeF Maximum) Limits() {
        int rows = int.Max(_component.ModularInputs.VisibleCount, _component.ModularOutputs.VisibleCount);
        SizeF minimum = SizeF.Max(_minimum(), new SizeF(0f, (StandardLayout.ParameterMinHeight * rows) - (2f * StandardLayout.IconPadding)));
        return (minimum, SizeF.Max(minimum, _maximum()));
    }

    private SizeF Limited(SizeF size) {
        (SizeF minimum, SizeF maximum) = Limits();
        return SizeF.Max(minimum, SizeF.Min(size, maximum));
    }

    private PaddingF Margins => new(ContentBox.Left - Bounds.Left, ContentBox.Top - Bounds.Top, Bounds.Right - ContentBox.Right, Bounds.Bottom - ContentBox.Bottom);

    protected override void LayoutCentralBox(Font font) {
        ContentBox = RectangleF.FromCenter(Pivot, ((IResizableAttributes)this).Size);
        CentralBox = RectangleF.FromCenter(Pivot, ContentBox.Size + new SizeF(2f * StandardLayout.IconPadding, 2f * StandardLayout.IconPadding));
        _widget.Iter(held => held.Responder.RegionBoundary = ContentBox);
    }

    protected override void LayoutInputParameters(Font font) {
        LayoutInputParameters(font, _component.ModularInputs.VisibleParameters, _component.ModularInputs.VisibleCount);
        toSeq(_component.ModularInputs.HiddenParameters).Iter(hidden => Optional(hidden.Attributes as InputParameterAttributes).Iter(held => held.AssignBounds(new RectangleF(Pivot, SizeF.Empty))));
    }

    protected override void LayoutOutputParameters(Font font) {
        LayoutOutputParameters(font, _component.ModularOutputs.VisibleParameters, _component.ModularOutputs.VisibleCount);
        toSeq(_component.ModularOutputs.HiddenParameters).Iter(hidden => Optional(hidden.Attributes as OutputParameterAttributes).Iter(held => held.AssignBounds(new RectangleF(Pivot, SizeF.Empty))));
    }

    // --- [DRAWING]

    protected override void DrawContent(Context context, Skin skin, Capsule capsule, Shade shade) => Session.Run(IO.lift(() => _paint(context, skin, shade, ContentBox)), unit);

    protected override void DrawForeground(Context context, Skin skin, Capsule capsule, Shade shade) {
        ColourInputCategories(_modular, context, capsule, _component.ModularInputs);
        ColourOutputCategories(_modular, context, capsule, _component.ModularOutputs);
        base.DrawForeground(context, skin, capsule, shade);
    }

    protected override void DrawForegroundDecorations(Context context, Skin skin, Capsule capsule, Shade shade) => DrawForegroundDecorations(_modular, context, skin, capsule, shade);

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

    private void Placed(SizeF size, PointF pivot) {
        ((IResizableAttributes)this).Size = size;
        Pivot = pivot;
    }

    Cursor? ICursorAwareAttributes.CursorAt(PointF point)
        => Bounds.Contains(point, 0.5f) ? ResizeCursor(point) : null;

    private Cursor? ResizeCursor(PointF point) {
        (SizeF minimum, SizeF maximum) = Limits();
        SizeF margins = Margins.Size;
        return new ResizingFrame(Bounds, minimum + margins, maximum + margins).CursorAt(point, Drags.Bands(minimum, maximum));
    }
}
