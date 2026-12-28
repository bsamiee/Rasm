using MaterialStudio.Repairs;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Storage.Files;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Editing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DrawingEditor {
    private const string Pieces = "";

    // --- [PATHS]

    private static Seq<(string Place, string Title, MaterialControl<field_stroke> Path)> Paths(StudioState state)
        => (from finish in state.Finish.ToSeq()
            let repairs = RepairEvent.Of(finish.Design)
            from path in finish.Design.Controls<field_stroke>().Filter(path => !repairs.Exists(held => string.Equals(held.Strokes, path.Step, StringComparison.Ordinal)))
            from place in path.Place.ToSeq()
            from at in finish.Design.Located(place).ToSeq()
            select (place, string.Join(" · ", at.Step.Title.Cons(toSeq(at.Path.Split('.', StringSplitOptions.RemoveEmptyEntries)).Init.Map(StateShape.Worded))), path)).Strict();

    private static Option<(string Place, string Title, MaterialControl<field_stroke> Path)> Follower(StudioState state)
        => Paths(state).Find(path => Some(path.Place) == state.Bench.Drawn) || (state.Laid.IsEmpty ? Paths(state).Head : None);

    private static Option<FilePath> Followed(StudioState state)
        => Follower(state).Match(
                Some: follower => state.Finish.Bind(finish => follower.Path.Source(finish.Design)),
                None: () => Inlay(state).Bind(static held => held.Value.File))
            .Bind(static source => FilePath.From(source).ToOption());

    private static Option<Placed<PieceDrawing>> Inlay(StudioState state) => state.Laid.Bind(static row => row.Overrides.Drawings).Find(static held => held.Value.File.IsSome);

    private static Option<UnitsNet.Length> Across(Seq<field_waypoint> places)
        => places.Map(static at => (double)at.position.X).Strict() switch {
            { IsEmpty: false } across => Some(UnitsNet.Length.FromMeters(across.Max(double.NegativeInfinity) - across.Min(double.PositiveInfinity))),
            _ => None,
        };

    private static Option<UnitsNet.Length> Drawn(StudioState state)
        => from follower in Follower(state)
           from finish in state.Finish
           from across in Across(follower.Path.Rows(static (ref field_stroke path) => ref path.waypoints).In<field_waypoint>(finish.Design).Map(static place => place.Row).Strict())
           select across;

    // --- [SOURCES]

    private static IO<Unit> Picked(StudioState state)
        => StudioPanel.Interface.Prompted(state.Document,
            from picked in Prompt.Of("Pick the curves and hatches of the drawing", new ObjectRequest(ObjectType.Curve | ObjectType.Hatch) {
                Maximum = None, Scope = Some(SelectionScope.Groups),
            }).Ask(state.Document)
            let drawn = new ObjectTarget.Ids(picked.Map(static row => row.ObjectId).Distinct().Strict())
            from laid in Follower(state).Match(
                Some: path => PieceDrawing.Lines(state.Document, drawn).Bind(lines => Led(state, path.Place, lines, None)),
                None: () => PieceDrawing.Read(state.Document, drawn).Bind(pieces => Written(state, pieces)))
            select laid);

    private static IO<VectorDrawing> Opened(FilePath file)
        => SvgFile.Read(file.To()).OffMainThread | @catch(static error => error.HasReason(ImagingReason.Unsupported), static error =>
            IO.fail<VectorDrawing>(Error.New(error.Code, LocalText.Write("This drawing holds something that cannot come along: {what}. Turn text into outlines and flatten filters, then choose the file again.", ("what", error.Message)), error)));

    private static VectorDrawing Sized(VectorDrawing drawing, UnitsNet.QuantityValue times) => drawing with { Unit = Some(drawing.Unit.IfNone(VectorDrawing.UserUnit) * times) };

    private static IO<Unit> Read(StudioState state, string path, FilePath file, Option<UnitsNet.Length> wide)
        => from drawing in Opened(file)
           from slack in IO.lift(Slack(state))
           from places in IO.lift(drawing.Waypoints(slack, state.Bench.Clears))
           from laid in Across(places).Filter(static width => width > UnitsNet.Length.Zero).Match(
               Some: own => StudioPanel.Interface.Ask(state.Document,
                   TextureImport.Sized("Size of the drawing", "Width", wide.IfNone(own), "Lines that state a width of their own grow with it."),
                   width => Led(state, path, Sized(drawing, width / own), file)),
               None: () => Led(state, path, drawing, file))
           select laid;

    private static IO<Unit> Inlaid(StudioState state, FilePath file, Option<Placed<PieceDrawing>> earlier)
        => from drawing in Opened(file)
           from own in IO.lift(Extent(drawing.Laid.Map(static row => row.Path)).ToFin(Fault.Of(RhinoReason.Missing, nameof(VectorDrawing.Shapes))))
           from asked in StudioPanel.Interface.Ask(state.Document,
               TextureImport.Sized("Size of the drawing", "Width", (from held in earlier
                                                                    from extent in Extent(held.Value.Pieces.Map(static piece => piece.Outline))
                                                                    select Quantities.From(extent.X, state.Units.Length)).IfNone(UnitsNet.Length.FromMeters(Quantities.Exact(own.X))),
                   "Then click where its lower left corner goes. Each piece takes the name of its layer or object in the file for its wood."),
               width => (from corner in earlier.Match(
                             Some: static held => IO.pure(new Plane(held.Origin, held.X, held.Y)),
                             None: () => Corner(state, width, own.Y / own.X))
                         from pieces in PieceDrawing.Read(state.Document, Sized(drawing, Quantities.Exact(width.Meters.ToDouble() / own.X)), corner)
                         from written in Written(state, pieces with { Value = pieces.Value with { File = Some(file.To()) } })
                         select written))
           select asked;

    private static Option<Vector2d> Extent(Seq<VectorPath> paths)
        => new VectorPath(paths.Bind(static path => path.Subpaths).Strict()).Bounds.Map(static box => new Vector2d(box.Size.X, box.Size.Y)).Filter(static size => size.X > 0d);

    private static IO<Plane> Corner(StudioState state, UnitsNet.Length width, double rise) {
        double across = Quantities.As(width, state.Units.Length);
        return StudioPanel.Interface.Prompted(state.Document, Prompt.Of("Click where the lower left corner of the drawing goes",
            new PointRequest().OnFaces(hit => state.Targets.Exists(target => target.Object == hit.Object.Id)).Previewed(pick => pick.Face.Map(hit => Upright(hit, pick.Point)).Map(at => new Widget(
                new WidgetPart(new Primitive.Path(at.Origin, at.PointAt(across, 0d), at.PointAt(across, rise * across), at.PointAt(0d, rise * across)) { Closed = true }) { Role = WidgetRole.Preview }))
                .IfNone(Widget.Empty)),
            pick => IO.lift(pick.Face.Map(hit => Upright(hit, pick.Point)).ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))).Ask(state.Document));

        static Plane Upright(FaceHit hit, Point3d at) {
            Plane face = new MappedPlacement(TextureMappingType.PlaneMapping) { Frame = hit.Plane.IfNone(hit.Frame) }.Aligned().Frame;
            return new Plane(at, face.XAxis, face.YAxis);
        }
    }

    private static IO<Unit> Written(StudioState state, Placed<PieceDrawing> pieces)
        => IO.lift(Fault.Unless(!pieces.Value.Pieces.IsEmpty, RhinoReason.Missing, nameof(PieceDrawing.Pieces))) >> Laid(state, "Lay a Drawing", [pieces]);

    private static IO<Unit> Again(StudioState state, FilePath file)
        => IO.lift(() => FilePath.From(DesignMaterial.FindAsset(state.Document, file.To()))).OnMainThread.Bind(found => Follower(state).Match(
            Some: path => Read(state, path.Place, found, Drawn(state)), None: () => Inlaid(state, found, Inlay(state))));

    private static Fin<UnitsNet.Length> Slack(StudioState state)
        => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Map(static finish => finish.Formed / finish.Texels / 2);

    private static IO<Unit> Led(StudioState state, string path, VectorDrawing drawing, Option<FilePath> file)
        => from slack in IO.lift(Slack(state))
           from places in IO.lift(drawing.Waypoints(slack, state.Bench.Clears)).OffMainThread
           from edit in IO.lift(() => MaterialEdit.Follow(path, drawing, slack, state.Bench.Clears, file.Map(static held => held.To()))).OffMainThread
           from written in StudioState.Source(state.Document).Write(new Commit<StudioState>("Follow a Drawing", now => StudioState.Designed.Changed(now, design => design.Edit(edit)).Map(next =>
               next.Finish.Map(finish => next.With(Holding(finish, places))).IfNone(next))))
           select written;

    private static MaterialFinish Holding(MaterialFinish finish, Seq<field_waypoint> places)
        => places.Map(static at => (double)(float.Max(at.position.X, at.position.Y) + at.width)).Max(0d) / finish.Formed.Meters.ToDouble() is > 1d and var repeats
            ? finish.Widened((int)double.Ceiling(repeats)) : finish;

    private static IO<Unit> Laid(StudioState state, string label, Seq<Placed<PieceDrawing>> pieces)
        => StudioState.Source(state.Document).Write(new Commit<StudioState>(label, now => now.With((_, own) => own with { Drawings = pieces })));

    // --- [CONTROLS]

    internal static Group<StudioState> Drawing { get; } = new(
        Row.Of<StudioState, string>("What follows it", static state => Some(Follower(state).Map(static path => path.Place).IfNone(Pieces)),
            static (state, place) => state.With(bench => bench with { Drawn = place }),
            static state => new Domain<string>.Offered((state.Laid.IsEmpty ? [] : Seq(Pieces)) + Paths(state).Map(static path => path.Place))) with {
            Shown = static state => !Paths(state).IsEmpty,
            Face = static (state, place) => new Item<string>(Paths(state).Find(path => string.Equals(path.Place, place, StringComparison.Ordinal)).Map(static path => path.Title).IfNone("Pieces of these walls")),
            Help = "Pieces are laid as in a marquetry, each named, or its layer, after its wood: satinwood, or satinwood, shaded. In an SVG the names are those of its layers and objects. A tool, a cut or a coat goes along the lines.",
        },
        Row.Of(static (StudioState state) => state.Bench.Clears) with {
            Name = "Clear inside closed lines",
            Shown = static state => Follower(state).IsSome,
            Help = "Takes out all that a closed line or a fill encloses, as the ground around letters. Off, the tool goes along the line.",
        },
        Row.Run<StudioState>("Pick in the Model", static state => Picked(state)) with {
            Help = "Closed curves, open curves and hatches in one plane, at their size. Pick them again after you change them.",
        },
        Row.Run<StudioState>("Choose a File…", static state => StockDialog.File("Choose a Drawing", new FileRules(FileChoice.Open) { Kinds = [("SVG", ["svg"])] }, state.Document)
            .Bind(file => Follower(state).Match(
                Some: path => Read(state, path.Place, file, Drawn(state).Filter(_ => Followed(state) == Some(file))),
                None: () => Inlaid(state, file, Inlay(state).Filter(held => held.Value.File == Some(file.To())))))) with {
            Help = "An SVG stays sharp at any size, and you set how wide it is. Pieces go where you click on the wall. A line larger than a repeat of the material makes the repeat larger, so nothing of it is cut off.",
        },
        StudioTools.Note("Followed", static state => Followed(state).Map(static file => LocalText.Write("Follows {file}", ("file", LocalText.Isolated(Path.GetFileName(file.To())))))
            || Conversions.Present(Laid(state) > 0 && Follower(state).IsNone, state).Map(static held => LocalText.Write("{count, plural, one {{count, number} drawn piece} other {{count, number} drawn pieces}}", ("count", Laid(held))))),
        Row.Run<StudioState>("Read the File Again", static state => Followed(state).Map(file => Again(state, file)).ToFin(Fault.Of(RhinoReason.Missing, nameof(SvgFile)))) with {
            Shown = static state => Followed(state).IsSome,
            Help = "Takes what you changed in the file since. A file that is not where it was is looked for beside the model.",
        },
        Row.Run<StudioState>("Take the Drawing Off", static state => Follower(state).Match(
            Some: path => StudioState.Source(state.Document).Write(new Commit<StudioState>("Take the Drawing Off", now => StudioState.Designed.Changed(now, design => design.Edit(path.Path.Reset())))),
            None: () => Laid(state, "Take the Drawing Off", []))) with {
            Shown = static state => Follower(state).IsSome ? Drawn(state).IsSome : Laid(state) > 0,
            Help = "The design goes back to its own.",
        }) {
        Name = "Drawing",
        Shown = static state => state.Finish.IsSome && (!state.Laid.IsEmpty || !Paths(state).IsEmpty),
    };

    private static int Laid(StudioState state) => state.Laid.Sum(static row => row.Overrides.Drawings.Sum(static drawing => drawing.Value.Pieces.Count));
}
