using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Canvases;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BodyScope(IDocumentObject Owner, Context Context, Skin Skin, Shade Shade, RectangleF Box);

public sealed record BodyFace(Func<SizeF> Minimum, Func<SizeF> Maximum, Action<BodyScope> Paint) {
    public Option<IResponsive> Responder { get; init; }
    public IO<Unit> Released { get; init; } = IO.pure(unit);
}

public closed record BodyPart {
    public sealed record Painted(Func<IDocumentObject, BodyFace> Face) : BodyPart;
}

public sealed record Body(params Seq<BodyPart> Parts) {
    private const string SizeKey = "Attr.Size";

    public bool Resizable { get; init; } = true;

    internal Seq<BodyFace> Faced(IDocumentObject owner)
        => Parts.Map(part => part switch {
            BodyPart.Painted { Face: var face } => face(owner),
        }).Strict();

    // --- [LAYOUT]

    internal static (SizeF Minimum, SizeF Maximum) Limits(Seq<BodyFace> faces)
        => faces.Fold(
            (Minimum: SizeF.Empty, Maximum: SizeF.Empty),
            static (held, face) => (Stacked(held.Minimum, face.Minimum()), Stacked(held.Maximum, SizeF.Max(face.Minimum(), face.Maximum()))));

    internal static SizeF Sized(IDocumentObject owner, Seq<BodyFace> faces) => Clamped(faces, owner.CustomValues.Get(SizeKey, new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight)));

    internal static Unit Resized(IAttributes attributes, Seq<BodyFace> faces, SizeF size) {
        attributes.Owner.CustomValues.Set(SizeKey, Clamped(faces, size).Round());
        attributes.InvalidateLayout();
        return unit;
    }

    private static SizeF Clamped(Seq<BodyFace> faces, SizeF size) {
        (SizeF minimum, SizeF maximum) = Limits(faces);
        return SizeF.Max(minimum, SizeF.Min(size, maximum));
    }

    internal static RectangleF Placed(RectangleF capsule, SizeF size)
        => new(new PointF(capsule.Center.X - size.Width / 2f, capsule.Bottom + StandardLayout.IconPadding), size);

    internal static Seq<(BodyFace Face, RectangleF Box)> Boxes(Seq<BodyFace> faces, RectangleF box)
        => faces.Zip(faces.Scan(0f, (top, face) => top + Share(faces, face, box.Height))).Map(row => (
            row.First,
            new RectangleF(box.Left, box.Top + row.Second, box.Width, Share(faces, row.First, box.Height))));

    private static float Share(Seq<BodyFace> faces, BodyFace face, float height)
        => faces.Sum(static held => held.Minimum().Height) switch {
            > 0f and var total => face.Minimum().Height + (height - total) * face.Minimum().Height / total,
            _ => height / int.Max(faces.Count, 1),
        };

    private static SizeF Stacked(SizeF above, SizeF below) => new(float.Max(above.Width, below.Width), above.Height + below.Height);

    // --- [DRAWING]

    internal static Unit Painted(IDocumentObject owner, Seq<BodyFace> faces, RectangleF box, Context context, Skin skin)
        => Boxes(faces, box).Iter(row => ignore(Session.Run(IO.lift(() => row.Face.Paint(new BodyScope(owner, context, skin, skin.Shades[owner], row.Box))))));

    // --- [RESPONSES]

    internal Unit Respond(IAttributes attributes, Responses responder, Seq<BodyFace> faces, Func<RectangleF> box) {
        Func<PointF, Option<Responses>> inside = point => Boxes(faces, box()).Find(row => row.Box.Contains(point)).Bind(static row => row.Face.Responder).Map(static held => held.Responder);
        responder.MouseDownHook += args => inside(args.ContentLocation).Map(target => target.MouseDown(args)).IfNone(Response.Ignored);
        responder.MouseSingleClickHook += args => inside(args.ContentLocation).Map(target => target.MouseSingleClick(args)).IfNone(Response.Ignored);
        responder.MouseDoubleClickHook += args => inside(args.ContentLocation).Map(target => target.MouseDoubleClick(args)).IfNone(Response.Ignored);
        responder.MouseWheelHook += args => inside(args.ContentLocation).Map(target => target.MouseWheel(args)).IfNone(Response.Ignored);
        responder.MouseDragHook += args => inside(args.ContentLocation).Map(target => target.MouseDrag(args)).IfNone(Response.Ignored);
        responder.MouseUpHook += args => inside(args.ContentLocation).Map(target => target.MouseUp(args)).IfNone(Response.Ignored);
        responder.MouseOverHook += args => inside(args.ContentLocation).Iter(target => target.MouseOver(args));
        responder.MouseLeaveHook += () => faces.Choose(static face => face.Responder).Iter(static held => held.Responder.MouseLeave());
        responder.KeyDownHook += args => faces.Choose(static face => face.Responder).Find(static held => held.Responder.HasFocus).Map(held => held.Responder.KeyDown(args)).IfNone(Response.Ignored);
        responder.KeyUpHook += args => faces.Choose(static face => face.Responder).Find(static held => held.Responder.HasFocus).Map(held => held.Responder.KeyUp(args)).IfNone(Response.Ignored);
        responder.TextInputHook += args => faces.Choose(static face => face.Responder).Find(static held => held.Responder.HasFocus).Map(held => held.Responder.TextInput(args)).IfNone(Response.Ignored);
        responder.RotationHook += args => faces.Choose(static face => face.Responder).Find(static held => held.Responder.HasFocus).Map(held => held.Responder.Rotation(args)).IfNone(Response.Ignored);
        responder.GotFocus += (_, _) => faces.Choose(static face => face.Responder).Iter(static held => held.Responder.HasFocus = true);
        responder.LostFocus += (_, _) => faces.Choose(static face => face.Responder).Iter(static held => held.Responder.HasFocus = false);
        return Resizable
            ? CanvasDrag.Attach(responder, static () => Optional(Editor.Instance?.Canvas), point => Resizing(attributes, faces, box(), point))
            : unit;
    }

    internal static Unit Released(DocumentObject owner, Seq<BodyFace> faces)
        => ignore(Session.Run(HostEvent.Of<ObjectDocumentEventArgs>(handler => owner.DocumentChanged += handler, handler => owner.DocumentChanged -= handler)
            .Within(args => when(args.NewDocument is null, faces.MapM(static face => face.Released).Map(static _ => unit)).As())
            .Scoped()));

    internal static Option<Cursor> Cursored(Seq<BodyFace> faces, RectangleF box, PointF point) {
        (SizeF minimum, SizeF maximum) = Limits(faces);
        return box.Contains(point, 0.5f) ? Optional(new ResizingFrame(box, minimum, maximum).CursorAt(point, CanvasDrag.Bands(minimum, maximum))) : None;
    }

    private static Option<CanvasDrag> Resizing(IAttributes attributes, Seq<BodyFace> faces, RectangleF box, PointF point) {
        (SizeF minimum, SizeF maximum) = Limits(faces);
        ResizingFrame frame = new(box, minimum, maximum, SnappingConstraints.CreateFromDocument(attributes.Owner.Document, attributes.Owner.InstanceId), SnappingSettings.Current);
        ResizeAction undo = new(attributes.Owner);
        return frame.Begin(point, CanvasDrag.Bands(minimum, maximum))
            ? new CanvasDrag(
                location => IO.lift(() => frame.Continue(location)).Bind(_ => IO.lift(() => Resized(attributes, faces, frame.Resized.Size))),
                IO.lift(() => Resized(attributes, faces, undo.Size))) {
                Commit = IO.lift(() => Optional(attributes.Owner.Document).Iter(document => document.Undo.Do(new VerbNoun("Resize", attributes.Owner.Nomen.Name), undo))),
            }
            : None;
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BodyAttributes : IAttributes, IResponsive, IResizableAttributes, ICursorAwareAttributes {
    private readonly IAttributes _inner;
    private readonly Seq<BodyFace> _faces;

    public BodyAttributes(IAttributes inner, Body body) {
        (_inner, _faces) = (inner, body.Faced(inner.Owner));
        Responder = Conversions.Cast<IResponsive>(inner, inner.Owner.InstanceId).Map(static held => held.Responder).ThrowIfFail();
        _ = body.Respond(this, Responder, _faces, () => Box);
        _ = Optional(inner.Owner as DocumentObject).Iter(owner => Body.Released(owner, _faces));
    }

    private RectangleF Box => Body.Placed(_inner.Bounds, Body.Sized(Owner, _faces));

    public Responses Responder { get; }

    public IDocumentObject Owner => _inner.Owner;

    public PointF Pivot { get => _inner.Pivot; set => _inner.Pivot = value; }

    public RectangleF Bounds => RectangleF.Union(_inner.Bounds, Box);

    public RectangleF AggregateBounds => RectangleF.Union(_inner.AggregateBounds, Box);

    public bool Snappable => _inner.Snappable;

    SizeF IResizableAttributes.Size { get => Body.Sized(Owner, _faces); set => Body.Resized(this, _faces, value); }

    public void Move(float dx, float dy) => _inner.Move(dx, dy);

    public bool IsCoincident(PointF point) => Box.Contains(point) || _inner.IsCoincident(point);

    public bool Intersects(RectangleF box) => box.Intersects(Box) || _inner.Intersects(box);

    public bool IsContained(RectangleF box) => box.Contains(Box) && _inner.IsContained(box);

    public bool ShowTooltipAt(PointF point) => !Box.Contains(point) && _inner.ShowTooltipAt(point);

    public bool HandleDoubleClick(PointF point) => !Box.Contains(point) && _inner.HandleDoubleClick(point);

    public void Layout(Shape shape) => _inner.Layout(shape);

    public void InvalidateLayout() => _inner.InvalidateLayout();

    public void InvalidateDisplay() => _inner.InvalidateDisplay();

    public void Draw(Context context, Skin skin) {
        _inner.Draw(context, skin);
        _ = Body.Painted(Owner, _faces, Box, context, skin);
    }

    public Cursor? CursorAt(PointF point)
        => Body.Cursored(_faces, Box, point).IfNoneUnsafe(() => _inner is ICursorAwareAttributes aware ? aware.CursorAt(point) : null);
}

internal sealed class VariableBodyAttributes : ComponentAttributes, IResizableAttributes, ICursorAwareAttributes {
    private readonly Seq<BodyFace> _faces;
    private RectangleF _box;

    public VariableBodyAttributes(Component owner, Body body) : base(owner) {
        _faces = body.Faced(owner);
        _ = body.Respond(this, Responder, _faces, () => _box);
        _ = Body.Released(owner, _faces);
    }

    SizeF IResizableAttributes.Size { get => Body.Sized(Owner, _faces); set => Body.Resized(this, _faces, value); }

    protected override void LayoutBounds(Shape shape) {
        base.LayoutBounds(shape);
        _box = Body.Placed(Bounds, Body.Sized(Owner, _faces));
        Bounds = RectangleF.Union(Bounds, _box);
    }

    protected override void PivotMoved(PointF oldPivot, PointF newPivot) {
        base.PivotMoved(oldPivot, newPivot);
        _box.Offset(newPivot - oldPivot);
    }

    public override bool IsCoincident(PointF point) => _box.Contains(point) || base.IsCoincident(point);

    public override void Draw(Context context, Skin skin) {
        base.Draw(context, skin);
        _ = Body.Painted(Owner, _faces, _box, context, skin);
    }

    Cursor? ICursorAwareAttributes.CursorAt(PointF point) => Body.Cursored(_faces, _box, point).IfNoneUnsafe((Cursor?)null);
}
