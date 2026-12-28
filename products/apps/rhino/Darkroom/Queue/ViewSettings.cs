using System.ComponentModel;
using System.Drawing;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Controls.Forms;
using Rhino;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("What a person sets on a view. The panel asks for one of them at a time, the command and a macro list them all")]
internal static class ViewSettings {
    internal static Field<QueuedRender, Option<Guid>> Look(LookLibrary looks)
        => Held("Views.Look", Property.Of(static (QueuedRender entry) => entry.Look), looks.Stacks.Map(static look => look.Id),
            id => looks.FindStack(id).Map(static look => look.DisplayName(LocalText.Culture)), (Document: "Views.DocumentLook", Missing: "Views.UnavailableLook"));

    internal static Field<QueuedRender, Option<Guid>> Environment(Seq<RenderContent> environments)
        => Held("Views.Environment", Property.Of(static (QueuedRender entry) => entry.Environment), environments.Map(static content => content.Id),
            id => environments.Find(content => content.Id == id).Map(static content => content.Name), (Document: "Views.DocumentEnvironment", Missing: "Views.UnavailableEnvironment"));

    private static Field<QueuedRender, Option<Guid>> Held(string key, Property<QueuedRender, Option<Guid>> member, Seq<Guid> offered,
        Func<Guid, Option<string>> named, (string Document, string Missing) words)
        => new Field<QueuedRender, Option<Guid>>(member with {
            Name = Wording.Write(LocalText.Culture, key),
            Domain = entry => new Domain<Option<Guid>>.Offered((Seq<Option<Guid>>(None, member.Read(entry).Flatten()) + offered.Map(Some)).Distinct().Strict()),
        }) {
            Face = (_, held) => new Item<Option<Guid>>(held.Match(
                Some: id => named(id).IfNone(() => Wording.Write(LocalText.Culture, words.Missing)),
                None: () => Wording.Write(LocalText.Culture, words.Document))),
        }.Styled(control: ControlKind.Menu);

    // --- [SIZES]

    internal static Field<QueuedRender, RenderSize> Sizes(Seq<RenderSize> document, Func<QueuedRender, Option<CameraView>> camera) {
        Seq<(RenderSize Size, string Label)> papers = FrameRatio.Regional(LocalText.Culture)
            .Map(static paper => (Size: (RenderSize)paper.RenderSize, Label: Wording.Write(LocalText.Culture, "Views.PaperSize", ("sheet", paper.Size.Name)))).Strict();
        return new Field<QueuedRender, RenderSize>(Property.Of(static (QueuedRender held) => held.Size) with {
            Name = Wording.Write(LocalText.Culture, "Views.Size"),
            Domain = entry => new Domain<RenderSize>.Offered(entry.Size.Cons(
                PixelsOf(entry.Size, camera(entry)).Filter(static pixels => pixels.Width > 0 && pixels.Height > 0)
                    .ToSeq().Bind(pixels => FrameRatio.Presets((double)pixels.Width / pixels.Height).Map<RenderSize>(static size => size))
                    + document + papers.Map(static paper => paper.Size)).Distinct()),
        }) {
            Face = (entry, value) => new Item<RenderSize>(papers.Find(paper => paper.Size == value).Map(static paper => paper.Label)
                .IfNone(() => Named(value, camera(entry)))),
        }.Styled(control: ControlKind.Menu);
    }

    internal static Seq<Field<Size, int>> Sides { get; } = [
        Side(nameof(Size.Width), "Views.Width", static size => size.Width, static (size, width) => size with { Width = width }),
        Side(nameof(Size.Height), "Views.Height", static size => size.Height, static (size, height) => size with { Height = height }),
    ];

    private static Field<Size, int> Side(string side, string key, Func<Size, int> read, Func<Size, int, Size> write)
        => new(new Property<Size, int>(new Key.Named(side), Wording.Write(LocalText.Culture, key), size => Some(read(size))) {
            Write = Some<Func<Size, int, Fin<Size>>>((size, length) => write(size, length)),
            Domain = static _ => new Domain<int>.Measured(Scale.Count.Within(1d, int.MaxValue)),
        });

    internal static Option<Size> PixelsOf(RenderSize size, Option<CameraView> camera)
        => size switch {
            RenderSize.Viewport => camera.Map(static view => view.Pixels),
            RenderSize.Fixed { Pixels: var pixels } => Some(pixels),
        };

    internal static string Named(RenderSize size, Option<CameraView> camera = default)
        => PixelsOf(size, camera).Map(pixels => Wording.Write(LocalText.Culture, "Views.PixelSize", ("w", pixels.Width), ("h", pixels.Height)))
            .IfNone(static () => Wording.Write(LocalText.Culture, "Views.Viewport"));

    // --- [LENS]

    [Description("How much the lens of a view takes in: a measure its camera has, and the value of it. The camera is the one the view is framed with")]
    internal static Seq<Field<(QueuedRender Entry, CameraView Camera)>> Framing { get; } = [
        (Row.Of<(QueuedRender Entry, CameraView Camera), CameraMeasure>("Framing", static held => Some(Measured(held)),
            static (held, measure) => measure.Of(held.Camera).ToFin(Fault.Of(RhinoReason.Unsupported, measure)).Bind(value => Framed(held, new CameraFraming(measure, value))),
            static held => new Domain<CameraMeasure>.Offered(Measures(held.Camera))) with {
            Face = static (_, measure) => new Item<CameraMeasure>(Wording.Write(LocalText.Culture, Word(measure))),
        }).Styled(control: ControlKind.Menu),
        Row.Of<(QueuedRender Entry, CameraView Camera), double>("Framing Value", static held => Measured(held).Of(held.Camera),
            static (held, value) => Framed(held, new CameraFraming(Measured(held), value)),
            static held => new Domain<double>.Measured(Measured(held) switch {
                CameraMeasure.FieldOfView => Scale.Angle.Within(new Limit(0d) { Excluded = true }, new Limit(double.Pi) { Excluded = true }),
                CameraMeasure.Extent { Unit: var unit } => Lengths(unit),
                CameraMeasure.FocalLength => Lengths(LengthUnit.Millimeters),
            })),
    ];

    private static Fin<(QueuedRender Entry, CameraView Camera)> Framed((QueuedRender Entry, CameraView Camera) held, CameraFraming framing)
        => framing.Apply(held.Camera).Map(camera => (held.Entry with { Framing = Some(framing) }, camera));

    private static Seq<CameraMeasure> Measures(CameraView camera)
        => toSeq(Enum.GetValues<CameraMeasureAxis>()).Bind(axis => Seq<CameraMeasure>(new CameraMeasure.FieldOfView(axis), new CameraMeasure.Extent(axis, camera.Unit)))
            .Add(new CameraMeasure.FocalLength()).Filter(measure => measure.Of(camera).IsSome).Strict();

    private static CameraMeasure Measured((QueuedRender Entry, CameraView Camera) held) {
        Seq<CameraMeasure> measures = Measures(held.Camera);
        return held.Entry.Framing.Map(static framing => framing.Measure).Filter(stated => measures.Exists(measure => measure == stated)).IfNone(() => measures[0]);
    }

    private static Scale Lengths(LengthUnit unit) => new Scale(new Notation.Number { Suffix = $" {unit.DisplaySymbol}" }).Above(new Limit(0d) { Excluded = true });

    private static string Word(CameraMeasure measure)
        => measure switch {
            CameraMeasure.FieldOfView { Axis: CameraMeasureAxis.Horizontal } => "Camera.HorizontalAngle",
            CameraMeasure.FieldOfView { Axis: CameraMeasureAxis.Vertical } => "Camera.VerticalAngle",
            CameraMeasure.FieldOfView => "Camera.DiagonalAngle",
            CameraMeasure.Extent { Axis: CameraMeasureAxis.Horizontal } => "Camera.HorizontalExtent",
            CameraMeasure.Extent { Axis: CameraMeasureAxis.Vertical } => "Camera.VerticalExtent",
            CameraMeasure.Extent => "Camera.DiagonalExtent",
            CameraMeasure.FocalLength => "Camera.FocalLength",
        };

    // --- [FORMATS]

    internal static Field<QueuedRender, Option<UnitRect>> Subject(Option<UnitRect> marked)
        => new Field<QueuedRender, Option<UnitRect>>(Property.Of(static (QueuedRender entry) => entry.Subject) with {
            Name = Wording.Write(LocalText.Culture, "Views.Subject"),
            Domain = entry => new Domain<Option<UnitRect>>.Offered(entry.View is RenderView.Snapshot ? [None]
                : Seq(marked, entry.Subject).Filter(static area => area.IsSome).Add(Some(UnitRect.Unit)).Add(None).Distinct().Strict()),
        }) {
            Face = static (entry, area) => new Item<Option<UnitRect>>(Wording.Write(LocalText.Culture, area.IsNone ? "Views.SubjectNone"
                : area == Some(UnitRect.Unit) ? "Views.SubjectWhole" : area == entry.Subject ? "Views.SubjectKept" : "Views.SubjectMarked")),
        }.Styled(control: ControlKind.Menu);
}
