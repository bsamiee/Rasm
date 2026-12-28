using MaterialStudio.Repairs;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Files;
using Rhino.DocObjects;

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
        => from follower in Follower(state)
           from finish in state.Finish
           from source in follower.Path.Source(finish.Design)
           from file in FilePath.From(source).ToOption()
           select file;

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
                None: () => from pieces in PieceDrawing.Read(state.Document, drawn)
                            from any in IO.lift(Fault.Unless(!pieces.Value.Pieces.IsEmpty, RhinoReason.Missing, nameof(PieceDrawing.Pieces)))
                            from written in Laid(state, "Lay a Drawing", [pieces])
                            select written)
            select laid);

    private static IO<Unit> Read(StudioState state, string path, FilePath file, Option<UnitsNet.Length> wide)
        => from drawing in SvgFile.Read(file.To()).OffMainThread | @catch(static error => error.HasReason(ImagingReason.Unsupported), static error =>
               IO.fail<VectorDrawing>(Error.New(error.Code, LocalText.Write("This drawing holds something that cannot come along: {what}. Turn text into outlines and flatten filters, then choose the file again.", ("what", error.Message)), error)))
           from slack in IO.lift(Slack(state))
           from places in IO.lift(drawing.Waypoints(slack, state.Bench.Clears))
           from laid in Across(places).Filter(static width => width > UnitsNet.Length.Zero).Match(
               Some: own => StudioPanel.Interface.Ask(state.Document,
                   TextureImport.Sized("Size of the drawing", "Width", wide.IfNone(own), "Lines that state a width of their own grow with it."),
                   width => Led(state, path, drawing with { Unit = Some(drawing.Unit.IfNone(VectorDrawing.UserUnit) * (width / own)) }, file)),
               None: () => Led(state, path, drawing, file))
           select laid;

    private static IO<Unit> Again(StudioState state, string path, FilePath file)
        => IO.lift(() => FilePath.From(DesignMaterial.FindAsset(state.Document, file.To()))).OnMainThread.Bind(found => Read(state, path, found, Drawn(state)));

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
            Help = "Pieces are laid as in a marquetry, each named, or its layer, after its wood: satinwood, or satinwood, shaded. A tool, a cut or a coat goes along the lines.",
        },
        Row.Of(static (StudioState state) => state.Bench.Clears) with {
            Name = "Clear inside closed lines",
            Shown = static state => Follower(state).IsSome,
            Help = "Takes out all that a closed line or a fill encloses, as the ground around letters. Off, the tool goes along the line.",
        },
        Row.Run<StudioState>("Pick in the Model", static state => Picked(state)) with {
            Help = "Closed curves, open curves and hatches in one plane, at their size. Pick them again after you change them.",
        },
        Row.Run<StudioState>("Choose a File…", static state => Follower(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(field_stroke))).Map(path => StockDialog
            .File("Choose a Drawing", new FileRules(FileChoice.Open) { Kinds = [("SVG", ["svg"])] }, state.Document).Bind(file => Read(state, path.Place, file, Drawn(state).Filter(_ => Followed(state) == Some(file)))))) with {
            Shown = static state => Follower(state).IsSome,
            Help = "An SVG stays sharp at any size. You set how wide it is. One larger than a repeat of the material makes the repeat larger, so nothing of it is cut off.",
        },
        StudioTools.Note("Followed", static state => Followed(state).Map(static file => LocalText.Write("Follows {file}", ("file", LocalText.Isolated(Path.GetFileName(file.To())))))
            || Conversions.Present(Laid(state) > 0 && Follower(state).IsNone, state).Map(static held => LocalText.Write("{count, plural, one {{count, number} drawn piece} other {{count, number} drawn pieces}}", ("count", Laid(held))))),
        Row.Run<StudioState>("Read the File Again", static state => (Follower(state), Followed(state)).Apply((path, file) => Again(state, path.Place, file)).As().ToFin(Fault.Of(RhinoReason.Missing, nameof(SvgFile)))) with {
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
