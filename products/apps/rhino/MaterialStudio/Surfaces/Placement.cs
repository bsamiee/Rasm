using System.Globalization;
using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using NetTopologySuite.Geometries;
using NetTopologySuite.Triangulate.Polygon;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Controls.Forms;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Surfaces;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Placement {
    // --- [SETTING_OUT]

    private static readonly Field<StudioState, double> s_along = Start("First brick along", static held => held.Along, static (_, held, at) => held.Begun(at),
        static (state, held) => Within(held, new Interval(0d, held.Reach), held.Uprights(Numbers(state, held))));

    private static readonly Field<StudioState, double> s_up = Start("First course up", static held => held.Up, static (_, held, at) => held with { Up = at, Taken = None, Met = held.Met.Filter(static edge => !edge.IsLevel).Strict() },
        static (state, held) => Within(held, new Interval(0d, held.Height), held.Ledges.Map(ledge => ledge.Below
            ? (ledge.At - Numbers(state, held).Map(static bond => bond.Brick.Height).IfNone(0d), LocalText.Write("Course ends at {height}", ("height", state.Units.Format(ledge.At))))
            : (ledge.At, LocalText.Write("Course starts at {height}", ("height", state.Units.Format(ledge.At)))))));

    private static readonly Field<StudioState, double> s_jointAlong = Joint("Joint along", static corner => corner.At, static (corner, at) => (at, corner.Up),
        static (corner, bond) => (corner.Face.Across, corner.Beside(bond.Joint.Beside)));

    private static readonly Field<StudioState, double> s_jointUp = Joint("Joint up", static corner => corner.Up, static (corner, at) => (corner.At, at),
        static (corner, _) => (corner.Face.Up, corner.Face.Ledges.Filter(ledge => ledge.Below == corner.IsTop).Map(ledge => (ledge.At, corner.IsTop ? "Course ends here" : "Course starts here")).Strict()));

    private static readonly Field<StudioState, double> s_bed = Row.Of<StudioState, double>("Bed joint", static state => Beds(state).Bind(static bed => bed.Joint.Read(bed.Finish.Design)),
        static (state, width) => Beds(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(UnitLayout.Above))).Bind(bed => bed.Joint.Written(bed.Finish.Design, width).Map(design => {
            double closing = bed.Bond.Closing(width / bed.Held.PerUnit(bed.Finish));
            return state.With(bed.Finish with {
                Design = design,
                Placed = Some(Quantities.From(closing, bed.Held.Units)),
                MappedScale = bed.Finish.IsMapped ? bed.Finish.MappedScale * closing / Quantities.As(bed.Finish.Width, bed.Held.Units) : bed.Finish.MappedScale,
            });
        })),
        static state => new Domain<double>.Measured(Beds(state).Map(bed => bed.Scale with {
            Detents = bed.Held.Ledges.Choose(ledge => bed.Held.Fitted(bed.Bond, ledge).Map(fit => new Detent(Meters(bed.Held, fit.Joint) / bed.Finish.Scale,
                LocalText.Write(ledge.Below ? "{count, plural, one {{count, number} course} other {{count, number} courses}} to {height}" : "{count, plural, one {{count, number} course} other {{count, number} courses}} under {height}",
                    ("count", fit.Count), ("height", state.Units.Format(ledge.At)))))).Strict(),
        }).IfNone(Scale.Length))) with {
        Shown = static state => Beds(state).IsSome,
        Help = "Changes the material everywhere it is used, and the size of its repeat, so every course is as high as you set it. Widths that bring whole courses to a sill or a head are marked.",
    };

    private static readonly Field<StudioState, double> s_least = Row.Of<StudioState, double>("Least cut",
        static state => Limited(state).Bind(static row => row.Least.Member.Read(row.Finish.Design)),
        static (state, share) => Limited(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(UnitLayout.Least))).Bind(row => row.Least.Member.Written(row.Finish.Design, share)
            .Map(design => state.With(row.Finish with { Design = design }))),
        static state => Limited(state).Map(static row => row.Least.Member.Domain(row.Finish.Design)).IfNone(static () => new Domain<double>.Measured(Scale.Percent))) with {
        Shown = static state => state.Bench.SettingOut.IsSome && Limited(state).Exists(static row => row.Least.Member.Read(row.Finish.Design).IsSome),
        Help = "Shortest part of a brick, tile or stone you accept, as a share of a whole one. The material keeps it, and starts that cut shorter come last.",
        Presets = [("Quarter", 0.25d), ("Third", 1d / 3d), ("Half", 0.5d)],
    };

    private static Option<(MaterialFinish Finish, Field<MaterialDesign, double> Least)> Limited(StudioState state)
        => from finish in state.Finish from layout in UnitLayout.Of(finish.Design).Last select (finish, layout.Least);

    private static Field<StudioState, double> Start(string name, Func<SettingOut, double> read, Func<StudioState, SettingOut, double, SettingOut> write, Func<StudioState, SettingOut, Scale> scale)
        => Row.Of<StudioState, double>(name, state => state.Bench.SettingOut.Map(held => Meters(held, read(held))),
            (state, meters) => Set(state, held => write(state, held, Quantities.As(UnitsNet.Length.FromMeters(Quantities.Exact(meters)), held.Units))),
            state => new Domain<double>.Measured(state.Bench.SettingOut.Map(held => scale(state, held)).IfNone(Scale.Length))) with {
            Shown = static state => state.Bench.SettingOut.IsSome,
        };

    private static Field<StudioState, double> Joint(string name, Func<BrickCorner, double> read, Func<BrickCorner, double, (double At, double Up)> put,
        Func<BrickCorner, LaidBond, (Interval Reach, Seq<(double At, string Name)> Stops)> range)
        => Row.Of<StudioState, double>(name, state => from held in state.Bench.SettingOut from corner in held.Taken select Meters(held, read(corner)),
            (state, meters) => Set(state, held => (from bond in Numbers(state, held)
                                                   from corner in held.Taken
                                                   let to = put(corner, Quantities.As(UnitsNet.Length.FromMeters(Quantities.Exact(meters)), held.Units))
                                                   select held.Moved(bond, corner, to.At, to.Up)).IfNone(held)),
            state => new Domain<double>.Measured((from row in Bonded(state)
                                                  from corner in row.Held.Taken
                                                  let stated = range(corner, row.Bond)
                                                  select Within(row.Held, stated.Reach, stated.Stops)).IfNone(Scale.Length)));

    private static StudioState Set(StudioState state, Func<SettingOut, SettingOut> change) => state.With(bench => bench with { SettingOut = bench.SettingOut.Map(change) });

    private static IO<Unit> Bring(StudioState state, Func<SettingOut, SettingOut> change) => state.Bring(bench => bench with { SettingOut = bench.SettingOut.Map(change) });

    private static double Meters(SettingOut held, double value) => Quantities.From(value, held.Units).Meters.ToDouble();

    private static Scale Within(SettingOut held, Interval reach, Seq<(double At, string Name)> stops)
        => Scale.Length.Within(Meters(held, reach.T0), Meters(held, reach.T1)) with { Detents = stops.Map(stop => new Detent(Meters(held, stop.At), stop.Name)).Strict() };

    // --- [EDGES]

    private static Option<(double Joint, int Count, bool Fits)> Between(StudioState state)
        => from bed in Beds(state)
           let levels = bed.Held.Met.Filter(static edge => edge.IsLevel).Strict()
           where levels.Count > 1
           from upper in toSeq(levels.OrderByDescending(static edge => edge.At)).Head
           from fit in bed.Held.Fitted(bed.Bond, (upper.At, upper.Ends))
           let joint = Meters(bed.Held, fit.Joint) / bed.Finish.Scale
           select (joint, fit.Count, bed.Scale.Nearest(joint).Refusal.IsNone);

    private static IO<Unit> Meet(StudioState state, WallEdge edge)
        => StudioState.Source(state.Document).Write(new Commit<StudioState>("Meet an Edge", now =>
            from row in Bonded(now).ToFin(Fault.Of(RhinoReason.Missing, nameof(LaidBond)))
            let placed = Set(now, held => held.Meeting(row.Bond, edge))
            from closed in Between(placed).Filter(static fit => fit.Fits).Match(Some: fit => s_bed.Member.Written(placed, fit.Joint), None: () => placed)
            select closed));

    private static string Titled(StudioState state, WallEdge edge) => LocalText.Write("{edge} at {place}", ("edge", edge.Name), ("place", state.Units.Format(edge.At)));

    private static string Marked(StudioState state, WallEdge edge, Option<CutPiece> cut)
        => edge.IsLevel ? cut.Map(piece => LocalText.Write("Courses are cut to {height}", ("height", state.Units.Format(piece.Height)))).IfNone("Courses meet it")
            : cut.Map(piece => LocalText.Write("Narrowest brick {length}", ("length", state.Units.Format(piece.Length)))).IfNone("Joints meet it");

    private static Option<string> OffModule(StudioState state) {
        return from row in Bonded(state)
               from finish in state.Shown.Finish
               from layout in UnitLayout.Of(finish.Design).Last
               let meters = row.Held.PerUnit(finish)
               let give = layout.Give
               from said in Conversions.Present(string.Join(' ', row.Held.Lengths
                       .Choose(length => Told("{size} long is off the module. {under} and {over} are on it.", "{size} long is off the module. {over} is the shortest on it.", row.Held.Tolerance, length, (row.Bond.Brick.Length, row.Bond.Joint.Beside, 0.5d), give.Beside, meters))
                   + Told("{size} high is off the module. {under} and {over} are on it.", "{size} high is off the module. {over} is the lowest on it.", row.Held.Tolerance, row.Held.Height, (row.Bond.Brick.Height, row.Bond.Joint.Above, 1d), give.Above, meters).ToSeq()))
               select said;

        Option<string> Told(string between, string least, double tolerance, double size, (double, double, double) unit, Option<(double Low, double High)> give, double meters)
            => from range in give
               from near in SettingOut.OffModule(size, unit, (range.Low / meters, range.High / meters), tolerance)
               select near.Under.Match(
                   Some: under => LocalText.Write(between, ("size", state.Units.Format(size)), ("under", state.Units.Format(under)), ("over", state.Units.Format(near.Over))),
                   None: () => LocalText.Write(least, ("size", state.Units.Format(size)), ("over", state.Units.Format(near.Over))));
    }

    // --- [BRICKS]

    private const int Fine = 256;

    private static Option<LaidBond> Numbers(StudioState state, SettingOut held) => state.Shown.Finish.Bind(held.Nearest);

    private static Option<(SettingOut Held, LaidBond Bond)> Bonded(StudioState state)
        => from held in state.Bench.SettingOut from bond in Numbers(state, held) select (held, bond);

    private static Option<(SettingOut Held, LaidBond Bond, MaterialFinish Finish, Property<MaterialDesign, double> Joint, Scale Scale)> Beds(StudioState state)
        => from held in state.Bench.SettingOut
           from finish in state.Finish
           from bond in held.Nearest(finish)
           from layout in UnitLayout.Of(finish.Design).Last
           let joint = layout.Above.Member
           let measured = joint.Measure(finish.Design).IfNone(Scale.Length)
           select (held, bond, finish, joint, layout.Give.Above.Map(give => measured.Within(give.Low, give.High)).IfNone(measured));

    private static IO<(MaterialFinish Finish, Fin<LaidBond> Bond)> Numbers(StudioState state, MaterialFinish finish)
        => LaidBond.Read(finish, state.Units.Length).OffMainThread.Map(bond => (Finish: finish, Bond: Fin.Succ(bond)))
            | @catch(RhinoResults.NotCancelled, error => IO.pure((Finish: finish, Bond: Fin.Fail<LaidBond>(error))));

    private static Option<MaterialFinish> Worn(StudioState state)
        => state.Selected.Head.Bind(static row => row.Material).Bind(id => state.Materials.Find(entry => entry.Id == id)).Bind(static entry => entry.Finish)
            .Filter(static finish => finish.IsMapped);

    private static IO<Option<SettingOut>> Read(StudioState state)
        => Worn(state).Traverse(finish => Numbers(state, finish)).As()
        .Bind(worn => SettingOut.Read(state.Document, state.Units, state.Targets, worn));

    internal static IO<Option<SettingOut>> Existing(StudioState state) => Worn(state).IsSome ? Read(state) : IO.pure(Option<SettingOut>.None);

    internal static IO<LaidSurface> Surface(StudioState state, MaterialFinish finish, Seq<ReachedSurface> reached, Option<UnitsNet.Length> detail = default) {
        Option<SettingOut> set = state.Bench.SettingOut.Filter(held => held.Bonds.Find((finish.Design, finish.Formed)).ForAll(static bond => bond.IsSucc));
        return from stones in IO.lift(() => WallArches.Stones(state.Document)).OnMainThread
               let split = reached.Filter(surface => !stones.ContainsKey(surface.Placed.Object.Id)).Strict().Partition(surface => set.Exists(held => held.Covers(surface)))
               let covered = split.First
               let others = split.Second
               from started in set.Filter(_ => !covered.IsEmpty).Traverse(held => Started(held).Map(surface => surface with {
                   Faces = surface.Faces.Filter(face => covered.Exists(row => row.Placed.Object.Id == face.Wall && (row.Faces.IsEmpty || !face.Face.Target.Face.IsSet || row.Faces.Exists(part => part == face.Face.Target.Face)))).Strict(),
               })).As()
               from worn in others.MapM(surface => (LaidSurface.Worn(state.Document, state.Units, finish, surface, detail).Map(static read => Some(read))
                   | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<LaidSurface>.None))).Map(read => (Surface: surface, Read: read)))
               let unworn = worn.Filter(static row => row.Read.IsNone).Map(static row => row.Surface).Strict()
               let bare = unworn.Filter(static surface => surface.Placed.Within.IsEmpty).Bind(static surface => WallFace.Targets(surface)).Strict()
               from usual in bare.IsEmpty ? IO.pure(LaidSurface.Empty)
                   : SettingOut.Read(state.Document, state.Units, bare).Bind(found => found.Traverse(Started).As()).Map(found => found.IfNone(new LaidSurface([], [], bare.Count)))
               select worn.Choose(static row => row.Read).Fold(started.IfNone(LaidSurface.Empty) + usual + new LaidSurface([], [], unworn.Count(static surface => !surface.Placed.Within.IsEmpty)), static (held, next) => held + next);

        IO<LaidSurface> Started(SettingOut held) => LaidBond.Read(finish, held.Units).OffMainThread.Map(bond => held.Placed(finish, bond));
    }

    internal static IO<LaidRun> Laid(StudioState state, MaterialFinish finish, Seq<ReachedSurface> reached, Option<UnitsNet.Length> detail = default)
        => Surface(state, finish, reached, Some(detail.IfNone(() => finish.Width / Fine))).Bind(surface => LaidRun.Read(finish, surface));

    private static Seq<(WallEdge Edge, Option<CutPiece> Cut)> Edges(SettingOut held) => held.Counted.Map(static count => count.Edges).IfNone(() => held.Edges.Map(static edge => (edge, Option<CutPiece>.None)));

    private static string Told(StudioState state, LaidStart start)
        => (double.IsFinite(start.Narrowest)
                ? LocalText.Write("Narrowest cut {least}, {bought, number} to buy", ("least", state.Units.Format(start.Narrowest)), ("bought", start.Bought))
                : LocalText.Write("Nothing cut, {bought, number} to buy", ("bought", start.Bought)))
            + (start.IsShort ? ". Under the least cut" : "");

    private static string Counted(StudioState state, SettingOut held)
        => state.Shown.Finish.Match(
            Some: finish => held.Bonds.Find((finish.Design, finish.Formed)).Map(bond => bond.Match(
                Succ: _ => held.Counted.Filter(count => count.At == held.At(finish)).Map(count => Summed(state, count.Run)).IfNone("Counting the bricks."),
                Fail: refusal => state.Unformed.IfNone(() => UnitLayout.Of(finish.Design).Exists(static layout => layout.IsTurned)
                    ? "This pattern lies at an angle, so it has no level courses to set out." : refusal.Message))).IfNone("Reading the bricks from the material."),
            None: static () => "Only a material with a design has bricks to count.");

    private static string Summed(StudioState state, LaidRun run)
        => (run.Cuts.IsEmpty ? LocalText.Write("{whole, number} whole, none cut. {bought, number} to buy.", ("whole", run.Whole), ("bought", run.Bought))
                : LocalText.Write("{whole, number} whole, {cut, number} cut, {short, number} of them under the least cut. The shortest is {least}. {bought, number} to buy.",
                    ("whole", run.Whole), ("cut", run.Cuts.Count), ("short", run.Cuts.Count(run.IsShort)), ("least", state.Units.Format(run.Narrowest)), ("bought", run.Bought)))
            + (run.Mitered is 0 ? "" : LocalText.Write(" {count, number} mitered at the corners.", ("count", run.Mitered)))
            + LaidSurface.Told(run.Left, "a bond is set out on flat faces alone");

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>(
            StudioTools.Note(nameof(StudioState.Stretched), static state => Some(LocalText.Write(
                "{count, plural, one {One wall was} other {{count, number} walls were}} cut where Material Studio was not running, and the pattern is stretched over the new faces.", ("count", state.Stretched.Count)))),
            Row.Run<StudioState>("Lay the New Faces", static state => UnfoldedPlacement.Renew(state.Document, "Lay the New Faces", state.Stretched).Map(static _ => unit)) with {
                Help = "The pattern runs on from the faces that stand, and those keep theirs.",
                Emphasis = Emphasis.Primary,
            },
            Row.Run<StudioState>("Select These Walls", static state => new MaterialTarget.Surfaces(state.Stretched.Map(SurfaceTarget.Whole).Strict()).Select(state.Document).Map(static _ => unit))) {
            Name = "Cut elsewhere", Shown = static state => !state.Stretched.IsEmpty,
        },
        WallArches.Rows,
        new Group<StudioState>(
            Row.Run<StudioState>("Set Out on the Selection", static state => Read(state)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Unsupported, nameof(WallFace)))))
                .Bind(held => state.SetOut("Set Out on the Selection", bench => bench with { SettingOut = Some(held) }))) with {
                Shown = static state => state.HasMaps && !state.Selected.IsEmpty && state.Bench.SettingOut.IsNone,
                Help = "Drag where the bond starts on flat faces. It runs on around the corners between them, and nothing changes in the model until you apply it.",
                Emphasis = Emphasis.Primary,
            },
            StudioTools.Note("Module", OffModule),
            Row.Each<StudioState, (WallEdge Edge, Option<CutPiece> Cut)>("Edges", static state => state.Bench.SettingOut.Map(Edges)) with {
                Ordered = false,
                Removable = false,
                Shown = static state => Bonded(state).IsSome,
                Identity = Some<Func<(WallEdge Edge, Option<CutPiece> Cut), Key>>(static row => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{row.Edge.Name} {row.Edge.Face} {row.Edge.At:R}"))),
                Holds = static (state, row) => state.Bench.SettingOut.Exists(held => held.Met.Exists(met => met == row.Edge)),
                Face = static (state, row) => new Item<(WallEdge Edge, Option<CutPiece> Cut)>(Titled(state, row.Edge)) {
                    Note = state.Bench.SettingOut.Filter(static held => held.Counted.IsSome).Map(_ => Marked(state, row.Edge, row.Cut)),
                },
                Activated = Some<Func<StudioState, (WallEdge Edge, Option<CutPiece> Cut), IO<Unit>>>(static (state, row) => Meet(state, row.Edge)),
                Help = "Take a sill, a head, a jamb or an end the bond has to meet, here or on the wall. A second level edge fits whole courses between the two. A second upright one centers the bond between them. Take one again to let it go.",
            },
            StudioTools.Note("Courses", static state => Between(state).Map(fit => LocalText.Write(fit.Fits
                    ? "{count, plural, one {{count, number} course fits} other {{count, number} courses fit}} between the two, with a bed joint of {joint}."
                    : "{count, plural, one {{count, number} course} other {{count, number} courses}} would need a bed joint of {joint}, more or less than this bond gives, so the lower edge alone is met.",
                ("count", fit.Count), ("joint", state.Units.Format(UnitsNet.Length.FromMeters(Quantities.Exact(fit.Joint))))))),
            s_along, s_up,
            Row.Of<StudioState, WallCorner>("Corner",
                static state => Bonded(state).Map(static row => row.Bond.Corner(row.Held.Return)),
                static (state, corner) => Set(state, held => Numbers(state, held).Map(bond => held.Turned(bond, bond.Shift(corner))).IfNone(held)),
                static state => new Domain<WallCorner>.Offered(Bonded(state).Map(static row => row.Bond.Corners).IfNone([]))) with {
                Shown = static state => Bonded(state).Exists(static row => row.Held.HasCorners),
                Face = static (_, corner) => new Item<WallCorner>(corner switch {
                    WallCorner.Bonded => "Bonded through",
                    WallCorner.Mitered => "Mitered",
                    WallCorner.Square => "Stopped square",
                }),
                Help = "Bonded Through shows the end of a corner brick on the next wall and buys it once. Mitered saws the bricks of both walls to meet at the edge. Stopped Square ends the next wall against this one, so the thickness of its tiles shows.",
            },
            Start("Shift at a corner", static held => held.Return, static (state, held, at) => Numbers(state, held).Map(bond => held.Turned(bond, at)).IfNone(held),
                static (state, held) => Numbers(state, held).Map(bond => Within(held, new Interval(-bond.Joint.Beside, double.Max(bond.Brick.Length, held.Return)),
                    [(-bond.Joint.Beside, "Bricks meet at the corner"), (0d, "Straight on"), (bond.Half, "Half a brick")])).IfNone(Scale.Length)) with {
                Shown = static state => state.Bench.SettingOut.Exists(static held => held.HasCorners),
                Help = "Half a brick lets the end of each corner brick show as a header on the next wall.",
            },
            s_bed, s_least,
            StudioTools.Note("Cuts", static state => state.Bench.SettingOut.Map(held => Counted(state, held))),
            Row.Each<StudioState, LaidStart>("Starts", static state => state.Bench.SettingOut.Bind(static held => held.Counted).Map(static count => count.Starts)) with {
                Ordered = false,
                Removable = false,
                Shown = static state => state.Bench.SettingOut.Exists(static held => held.Counted.IsSome),
                Identity = Some<Func<LaidStart, Key>>(static start => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{start.Name} {start.Along:R}"))),
                Face = static (state, start) => new Item<LaidStart>(start.Name) { Note = Some(Told(state, start)) },
                Hovered = Some<Func<StudioState, Option<LaidStart>, IO<Unit>>>(static (state, start) => Bring(state, held => start.Match(
                    Some: row => held with { Along = row.Along, Before = held.Before || Some(held.Along), Taken = None },
                    None: () => held.Before.Map(at => held with { Along = at, Before = None }).IfNone(held)))),
                Activated = Some<Func<StudioState, LaidStart, IO<Unit>>>(static (state, start) => StudioState.Source(state.Document).Write(
                    new Commit<StudioState>("Start the Bond", now => Set(now, held => held.Begun(start.Along))))),
                Help = "Starts that meet a corner, a jamb or the middle of a pier or an opening. Rest on one to see it on the wall. Those with the longest cuts come first, and those under the least cut last.",
            },
            Row.Run<StudioState>("Move a Joint…", static state => StudioPanel.Interface.Prompted(state.Document,
                from row in IO.lift((from held in state.Bench.SettingOut from count in held.Counted select (Held: held, count.Run)).ToFin(Fault.Of(RhinoReason.Missing, nameof(LaidCount))))
                from picked in Prompt.Of("Pick a joint of the bond", new PointRequest().OnFaces(hit => Lies(row.Held, hit))).Ask(state.Document)
                from corner in IO.lift(picked.Face.Bind(row.Run.Corner).ToFin(Fault.Of(RhinoReason.Missing, nameof(BrickCorner))))
                from to in Prompt.Of("Pick where the joint goes", new PointRequest { Base = Some(corner.Place), Guide = new Guide { Constraint = Some<GuideConstraint>(corner.Face.Frame) } }).Ask(state.Document)
                from spot in IO.lift(() => corner.Face.Frame.RemapToPlaneSpace(to.Point, out Point3d at) ? Fin.Succ(at) : Fault.Of(RhinoReason.Declined, to.Point))
                from moved in StudioState.Source(state.Document).Write(new Commit<StudioState>("Move a Joint", now => Set(now, held =>
                    held.Targets == row.Held.Targets ? Numbers(now, held).Map(bond => held.Moved(bond, corner, spot.X, spot.Y)).IfNone(held) : held)))
                select moved)) with {
                Shown = static state => state.Bench.SettingOut.Exists(static held => held.Counted.IsSome),
                Help = "Pick a joint and the place it goes to, with every snap of Rhino. On the wall, the joint nearest the pointer has a grip that does the same.",
            },
            Row.Run<StudioState>("Cancel Setting Out", static state => state.SetOut("Cancel Setting Out", static bench => bench.Laid)) with {
                Shown = static state => state.Bench.SettingOut.IsSome,
            }) { Name = "Set out" },
        DesignMaterial.Mapping.Under(StudioTools.Finished),
        new Group<StudioState>(
            Row.Of(Property.Of(static (StudioState state) => state.Bench.Shape) with {
                Domain = static _ => new Domain<TextureMappingType>.Offered([TextureMappingType.None, TextureMappingType.MeshMappingPrimitive,
                    TextureMappingType.BoxMapping, TextureMappingType.PlaneMapping, TextureMappingType.CylinderMapping, TextureMappingType.SphereMapping,
                    TextureMappingType.SurfaceParameters, TextureMappingType.OcsMapping]),
            }) with {
                Name = "Mapping",
                Face = static (_, shape) => new Item<TextureMappingType>(shape switch {
                    TextureMappingType.None => "As it is",
                    TextureMappingType.MeshMappingPrimitive => "Around corners",
                    TextureMappingType.BoxMapping => "Box",
                    TextureMappingType.CylinderMapping => "Cylinder",
                    TextureMappingType.SphereMapping => "Sphere",
                    TextureMappingType.PlaneMapping => "Planar",
                    TextureMappingType.SurfaceParameters => "Surface",
                    TextureMappingType.OcsMapping => "OCS",
                    _ => StateShape.Worded(shape.ToString()),
                }),
                Shown = static state => state.HasMaps,
                Help = "The pattern starts at the point you pick. Around Corners runs over everything selected, corners and reveals included. "
                    + "A round tower shows a joint opposite that point unless whole repeats fit around it, and on a dome the pattern narrows toward the crown.",
            },
            Row.Of(static (StudioState state) => state.Bench.SizesAtPick) with {
                Name = "Size with a second point",
                Shown = static state => state.HasMaps && new MappedPlacement(state.Bench.Shape).IsMeasured,
            },
            Row.Run<StudioState>("Pick a Face", static state => Picked(state, face: true)),
            Row.Run<StudioState>("Pick an Object", static state => Picked(state, face: false))) { Name = "Place by picking", Shown = static state => state.Appearance.IsSome },
        new Group<StudioState>(
            Row.Of(static (StudioState state) => state.Bench.ReplacesFaces) with {
                Name = "Replace per-face materials",
                Help = "When whole objects take the material, clear the materials set on their faces.",
            },
            Row.Run<StudioState>("Current Layer", static state => Layers.Table.Current(state.Document).Bind(layer =>
                state.Assign(state.Shown, new MaterialTarget.ByLayer(new ComponentRef<Layer>(layer.Id))))) with {
                Help = "Objects that take their material from the layer follow.",
            },
            Row.Run<StudioState>("Ground Plane", static state => state.Assign(state.Shown, new MaterialTarget.Ground())),
            Row.Run<StudioState>("Displace Object Mesh", static state => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
                .Map(finish => finish.Displace(state.Document, state.Selected.Map(static row => row.Target.Object).Distinct().Strict()))) with {
                Shown = static state => state.Finish.Exists(static finish => !finish.Displacement) && !state.Selected.IsEmpty
                    && state.Selected.ForAll(static row => !row.Target.Face.IsSet),
                Help = "Apply the height map to whole objects, in every display mode.",
            },
            Row.Run<StudioState>("Assign a Baked Copy", MaterialFiles.BakedCopy) with {
                Shown = static state => state.Finish.IsSome && !state.Selected.IsEmpty,
                Help = "A Physically Based material that keeps its source design.",
            },
            Row.Run<StudioState>("Texture Mapping in Rhino", static state => new HostPanel(Rhino.UI.PanelIds.ObjectProperties).Show(state.Document)) with {
                Shown = static state => !state.Selected.IsEmpty,
            }) { Name = "Elsewhere", Shown = static state => state.Appearance.IsSome },
    ];

    // --- [HANDLES]

    internal static Widget Model(WidgetState<StudioState> state)
        => state.Value.Bench.Original || !state.Session.Shows(StudioTools.Place)
            ? Widget.Empty
            : state.Value.Bench.SettingOut.Match(Some: held => Starting(state, held), None: () => Repeating(state));

    private static Widget Starting(WidgetState<StudioState> state, SettingOut held) {
        StudioState studio = state.Value;
        Plane at = held.Starting.Frame with { Origin = held.Point(held.Up) };
        Ray3d rise = new(held.Point(0d), at.YAxis);
        Handle along = Handles.Of(new PartMotion.Along(state.Of(s_along.Member), new Track(held.Course(held.Up), 0d, held.Reach)) { FollowsTangent = true })
            .Arrowed(new Plane(Point3d.Origin, Vector3d.XAxis), 20d);
        Handle up = Handles.Along(state.Of(s_up.Member), rise).Arrowed(new Plane(rise.Position, rise.Direction), 20d);
        Option<LaidCount> counted = from finish in studio.Shown.Finish
                                    from count in held.Counted
                                    where count.At == held.At(finish)
                                    select count;
        Seq<Widget> parts = [
            along, up,
            .. Beds(studio).Map(bed => Bedded(state, held, bed.Bond, bed.Finish.Scale)).ToSeq(),
            .. Numbers(studio, held).Map(bond => Brick(held, bond, WidgetRole.Line)).ToSeq(),
            .. state.Held ? [] : Edges(held).Map(row => Edged(studio, held, row.Edge, row.Cut)),
            .. state.Held ? [] : counted.Bind(count => Numbers(studio, held).Map(bond => count.Starts.Filter(start => double.Abs(start.Along - held.Along) > held.Tolerance)
                .Map(start => Offered(state, held, bond, start)))).IfNone([]),
            .. counted.Map(count => Taking(studio, held, count)).ToSeq(),
            .. held.Taken.Map<Widget>(corner => Handles.Of(new Drag(
                new PartMotion.Translate(state.Of(s_jointAlong.Member), corner.Face.Frame, Axes.X), new PartMotion.Translate(state.Of(s_jointUp.Member), corner.Face.Frame, Axes.Y)) {
                Base = Some<ScalarPoint>(corner.Face.Frame.Origin),
            }).Gripped(static grip => grip with { Readout = None })).ToSeq(),
            .. counted.Filter(_ => !state.Held).Map(count => Sided(studio, held, count.Run)).ToSeq(),
            .. (from finish in studio.Shown.Finish
                from bond in held.Bond(finish)
                select Widget.Deferred((held.At(finish), held.Targets, state.Held), Cuts(studio, held, finish, bond, state.Held), requiredForPresentation: false)).ToSeq(),
            .. state.Held ? [] : (studio.Shown.Finish.ToSeq() + studio.Rival.Bind(static other => other.Finish).ToSeq()).Filter(finish => !held.Bonds.ContainsKey((finish.Design, finish.Formed))).Map(finish =>
                Widget.Deferred((finish.Design, finish.Formed), Numbers(studio, finish).Bind(row => Bring(studio, now => now.With(row.Finish, row.Bond))).Map(static _ => Widget.Empty), requiredForPresentation: false)),
        ];
        return Monoid.combine(parts);
    }

    private static WidgetPart Brick(SettingOut held, LaidBond bond, WidgetRole role) {
        Plane at = held.Starting.Frame with { Origin = held.Point(held.Up) };
        return new WidgetPart(new Primitive.Path(at.Origin, at.PointAt(bond.Brick.Length, 0d), at.PointAt(bond.Brick.Length, bond.Brick.Height), at.PointAt(0d, bond.Brick.Height)) { Closed = true }) { Role = role };
    }

    private static Widget Edged(StudioState state, SettingOut held, WallEdge edge, Option<CutPiece> cut) {
        const double Arm = 4d;
        Seq<(WallFace Face, Point3d From, Point3d To)> lines = held.Beside(edge).Bind(face => face.Lying(edge.IsLevel, edge.At).Map(line => (face, line.From, line.To))).Strict();
        bool met = held.Met.Exists(at => at == edge);
        WidgetPart line = new(lines.IsEmpty ? Seq<Primitive>(new Primitive.Geometry(held.Course(edge.At))) : lines.Map<Primitive>(static row => new Primitive.Path(row.From, row.To)).Strict()) {
            Role = WidgetRole.Edge,
            Input = new PartInput.Press(new StateEdit((_, _) => Meet(state, edge))) { Key = Some<Key>(new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{edge.Name} {edge.Face} {edge.At:R}"))) },
            Style = met ? new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Captured), Reveal = WidgetReveal.Always } : WidgetStyle.Empty,
            Tooltip = Some($"{Titled(state, edge)}. {(met ? "Click to let it go" : "Click to have the bond meet it")}"),
        };
        return held.Counted.IsNone ? line : line + lines.Head.Map<Widget>(row => new WidgetPart(cut.IsNone ? Seq<Primitive>(new Primitive.Path(On(3d * Arm, 0d), On(Arm / 2d, 0d)) { End = DimensionStyle.ArrowType.SolidTriangle }) : [Across(1d), Across(-1d)]) {
            Role = WidgetRole.Axis,
            Frame = new PartFrame.Sized(row.Face.Frame with { Origin = (row.From + row.To) / 2d }),
            Style = held.Counted.Exists(count => cut.Exists(count.Run.IsShort)) ? new WidgetStyle { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Refused) } : WidgetStyle.Empty,
            Group = Some(line),
            Tooltip = Some(Marked(state, edge, cut)),
        }).IfNone(Widget.Empty);

        ScalarPoint On(double away, double aside) => edge.IsLevel ? new(aside, edge.Ends ? -away : away, 0d) : new(edge.Ends ? -away : away, aside, 0d);

        Primitive Across(double way) => new Primitive.Path(On(Arm, -way * Arm), On(3d * Arm, way * Arm));
    }

    private static Widget Offered(WidgetState<StudioState> state, SettingOut held, LaidBond bond, LaidStart start) {
        SettingOut there = held.Begun(start.Along);
        WidgetPart mark = new(new Primitive.Path(ScalarPoint.Origin)) {
            Role = WidgetRole.Handle,
            Frame = new PartFrame.Model(there.Starting.Frame with { Origin = there.Point(there.Up) }),
            Input = new PartInput.Choose(state.Of(s_along.Member), start.Along),
            Style = new WidgetStyle { Point = PointStyle.RoundControlPoint, Stroke = start.IsShort ? Some<WidgetPaint>(WidgetStyleSheet.Refused) : None },
            Tooltip = Some($"{start.Name}. {Told(state.Value, start)}"),
        };
        return mark + (Widget)(Brick(there, bond, WidgetRole.Preview) with { Group = Some(mark), Style = new WidgetStyle { Reveal = WidgetReveal.Engaged } });
    }

    private static Widget Taking(StudioState state, SettingOut held, LaidCount count) {
        return state.Picking(count.At, new SurfaceTool(hit => Lies(held, hit), (hit, _) => Take(Some(hit))) {
            Hovered = (hit, _) => Take(hit),
            Tooltip = static _ => Some("Drag the joint nearest the pointer onto an edge, a middle or anything Rhino snaps to"),
        }, static bench => bench with { SettingOut = bench.SettingOut.Map(static now => now with { Taken = None }) });

        IO<Unit> Take(Option<FaceHit> hit)
            => hit.Bind(count.Run.Corner).Map(corner => Bring(state, now => now.Counted.Exists(stands => stands.At == count.At)
                && !now.Taken.Exists(taken => ReferenceEquals(taken.Face, corner.Face) && (taken.At, taken.Up) == (corner.At, corner.Up)) ? now with { Taken = Some(corner) } : now)).IfNone(unitIO);
    }

    private static bool Lies(SettingOut held, FaceHit hit)
        => hit.Piece.Within.IsEmpty && held.Targets.Exists(target => target.Object == hit.Object.Id && (!target.Face.IsSet || target.Face == hit.Face));

    private static Widget Bedded(WidgetState<StudioState> state, SettingOut held, LaidBond bond, double scale) {
        Bound<double> bed = state.Of(s_bed.Member);
        double pitch = bond.Brick.Height + bed.Value.Map(width => width * scale).IfNone(bond.Joint.Above);
        Option<Widget> handle = held.Sill(bond).Map(sill => (sill.Count, Foot: new Ray3d(held.Point(held.Up + sill.Count * bond.Brick.Height), held.Starting.Frame.YAxis)))
            .Map<Widget>(row => Handles.Along(bed, row.Foot, row.Count * scale).Arrowed(new Plane(row.Foot.Position, row.Foot.Direction), 6d, 18d));
        Seq<Primitive> courses = state.Holds(s_bed.Member) ? held.Faces.Bind(face => face.Courses(held.Up, pitch)).Strict() : [];
        return handle.IfNone(Widget.Empty) + (courses.IsEmpty ? Widget.Empty : new WidgetPart(courses) { Role = WidgetRole.Preview });
    }

    private static IO<Widget> Cuts(StudioState state, SettingOut held, MaterialFinish finish, LaidBond bond, bool dragged)
        => from run in held.Laid(finish, bond).OffMainThread
           from starts in dragged ? IO.pure(Seq<LaidStart>())
               : held.Counted.Filter(count => count.At with { Along = held.Along } == held.At(finish)).Map(static count => IO.pure(count.Starts))
                   .IfNone(() => held.Starts(finish, bond).OffMainThread)
           from kept in unless(dragged, Bring(state, now => now with {
               Counted = Some(new LaidCount(held.At(finish), run, starts, held.Edges.Map(edge => (edge, run.Cut(held.Beside(edge), edge.IsLevel, edge.At))).Strict())),
           })).As()
           select Shaded(run) + (dragged ? Sided(state, held, run) : Widget.Empty);

    private static Widget Sided(StudioState state, SettingOut held, LaidRun run) {
        (WallFace face, double at, Point3d place) = held.Taken.Map(static corner => (corner.Face, corner.At, corner.Place)).IfNone(() => (held.Starting, held.Along, held.Point(held.Up)));
        (Option<CutPiece> left, Option<CutPiece> right) = run.Beside(held.Wall(face), at, held.Tolerance);
        return new WidgetPart(new Primitive.Label(string.Join('\n', Said(left, "Narrowest on the left {length}", "Whole on the left"), Said(right, "Narrowest on the right {length}", "Whole on the right")), place) { Places = LabelPlace.Beside }) {
            Role = WidgetRole.Readout,
            Style = (left.ToSeq() + right.ToSeq()).Exists(run.IsShort) ? new WidgetStyle { Ink = Some<WidgetPaint>(WidgetStyleSheet.Refused) } : WidgetStyle.Empty,
        };

        string Said(Option<CutPiece> cut, string narrowest, string whole) => cut.Map(piece => LocalText.Write(narrowest, ("length", state.Units.Format(piece.Length)))).IfNone(whole);
    }

    private static Widget Shaded(LaidRun run) {
        (Seq<CutPiece> small, Seq<CutPiece> longer) = run.Cuts.Partition(run.IsShort);
        return Filled(longer, WidgetStyleSheet.Ink, 0.28d) + Filled(small, WidgetStyleSheet.Refused, 0.7d);

        Widget Filled(Seq<CutPiece> cuts, ColorBinding color, double alpha) {
            Seq<Point3d> corners = cuts.Bind(cut => {
                Seq<LinearRing> rings = cut.Piece.Outline.Flattened(double.Max(cut.Face.Slack, run.Joint / 4d))
                    .Map(static ring => GeometryFactory.Default.CreateLinearRing([.. ring.Map(static at => new Coordinate(at.Real, at.Imaginary))])).Strict();
                Geometry parts = PolygonTriangulator.Triangulate(GeometryFactory.Default.CreatePolygon(rings[0], [.. rings.Tail]));
                return toSeq(Range(0, parts.NumGeometries)).Bind(part => toSeq(parts.GetGeometryN(part).Coordinates.Take(3)))
                    .Map(corner => cut.Face.Standing * new Point3d(corner.X, corner.Y, -run.Joint / 8d));
            }).Strict();
            return corners.IsEmpty ? Widget.Empty : new WidgetPart(new Primitive.Built(corners, _ => Scopes.Transfer(static () => new Mesh(), mesh => IO.lift(() => {
                mesh.Vertices.AddVertices(corners);
                ignore(mesh.Faces.AddFaces(toSeq(Range(0, corners.Count / 3)).Map(static index => new MeshFace(3 * index, 3 * index + 1, 3 * index + 2))));
                return Seq<GeometryBase>(mesh);
            })))) {
                Style = new WidgetStyle { Fill = WidgetStyleSheet.Tint(color, alpha), Width = Some<Scalar>(0d), Reveal = WidgetReveal.Always },
            };
        }
    }

    private static Widget Repeating(WidgetState<StudioState> state)
        => (from surface in state.Value.Selected.Head.Filter(_ => state.Value.Finish.Exists(static finish => !finish.IsMapped))
            from frame in surface.Target.Frame(state.Document)
            let width = state.Of(StudioTools.Finished.Lift(DesignMaterial.RepeatWidth.Member))
            let turn = state.Of(StudioTools.Finished.Lift(DesignMaterial.Rotation.Member))
            let reach = Handles.Reach(width, turn, frame)
            let across = ScalarPoint.Polar(frame, width, turn)
            let up = (Scalar)turn + double.Pi / 2d
            let tile = new WidgetPart(new Primitive.Path(frame.Origin, across, across.Around(frame, width, up), ScalarPoint.Polar(frame, width, up)) {
                Closed = true,
            }) { Role = WidgetRole.Guide }
            select reach.Gripped(grip => grip with { Readout = Readout.Of($"{width}  ·  {turn}"), Tooltip = DesignMaterial.RepeatWidth.Help })
                + tile).IfNone(Widget.Empty);

    extension(MaterialPlacement placement) {
        private Widget Outline(DocumentUnits units)
            => placement.Width.Filter(_ => placement.IsMeasured).Map(length => (Length: length, Width: Quantities.As(length, units.Length), placement.Frame)).Map(row => new Widget(
                new WidgetPart(new Primitive.Path(row.Frame.Origin, row.Frame.PointAt(row.Width, 0d), row.Frame.PointAt(row.Width, row.Width), row.Frame.PointAt(0d, row.Width)) {
                    Closed = true,
                }) { Role = WidgetRole.Guide },
                new WidgetPart(new Primitive.Path(row.Frame.Origin, row.Frame.PointAt(row.Width, 0d)) {
                    End = DimensionStyle.ArrowType.OpenArrow,
                }) { Role = WidgetRole.Axis },
                new WidgetPart(new Primitive.Label(units.Format(row.Length), row.Frame.PointAt(row.Width / 2d, 0d)) {
                    Places = LabelPlace.Beside,
                }) { Role = WidgetRole.Readout })).IfNone(Widget.Empty);
    }

    // --- [ACCEPTING]

    internal static Fin<IO<Unit>> Accepted(StudioState state)
        => from held in state.Bench.SettingOut.ToFin(Fault.Of(RhinoReason.Missing, nameof(SettingOut)))
           from mine in Laid(state, held, state.Shown, held.Walls(state.Beside))
           from theirs in state.Beside.Bind(wall => state.Rival.Map(other => (Other: other, Wall: wall))).Traverse(row => Laid(state, held, row.Other, Some(row.Wall))).As()
           select Settled(state, theirs.IfNone(unitIO) >> mine);

    internal static Fin<IO<Unit>> Kept(StudioState state, Candidate candidate)
        => from held in state.Bench.SettingOut.ToFin(Fault.Of(RhinoReason.Missing, nameof(SettingOut)))
           from everywhere in Laid(state, held, candidate, held.Walls())
           select Settled(state, everywhere);

    private static Fin<IO<Unit>> Laid(StudioState state, SettingOut held, Candidate candidate, Option<MaterialTarget> walls)
        => from appearance in candidate.Appearance.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialAppearance)))
           from target in walls.ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget)))
           let row = held.On(appearance, target)
           select state.Assign(candidate with { Appearance = Some(row.Appearance) }, row.Target, row.Placement) >> held.Courses(state.Document, target, candidate.Finish);

    private static IO<Unit> Settled(StudioState state, IO<Unit> assigned)
        => Commits.Commit(state.Document, "Set Out the Bond", assigned >> state.SetOut("Set Out the Bond", static bench => bench.Laid));

    // --- [PICKING]

    internal static bool Takes(FaceHit hit, bool face)
        => SurfaceTarget.Accepts(hit.Object) && (!face || (hit.Piece.Within.IsEmpty && SurfaceTarget.IsFace(hit.Face)));

    internal static IO<Unit> Asked(StudioState state, string prompt, Func<FaceHit, bool> accepts, Func<FaceHit, IO<Unit>> picked)
        => StudioPanel.Interface.Prompted(state.Document, Prompt.Of(prompt, new PointRequest().OnFaces(accepts),
            pick => IO.lift(pick.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit)))).Bind(picked)).Ask(state.Document));

    internal static IO<Unit> Sampled(StudioState state, string prompt, Func<RenderMaterial, IO<Unit>> picked)
        => Asked(state, prompt, static _ => true, hit => new SurfaceTarget(hit.Piece.Object.Id, hit.Face).Material(state.Document).Bind(picked));

    private static IO<Unit> Picked(StudioState state, bool face) {
        TextureMappingType shape = (state.HasMaps, state.Bench.Shape, face) switch {
            (false, _, _) => TextureMappingType.None,
            (_, TextureMappingType.OcsMapping, true) => TextureMappingType.BoxMapping,
            _ => state.Bench.Shape,
        };
        bool Accept(FaceHit hit) => Takes(hit, face) && (shape is TextureMappingType.None || (hit.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None);

        (Reach Reach, MaterialTarget Target) On(FaceHit hit)
            => shape is TextureMappingType.MeshMappingPrimitive && state.Selected.Exists(row => row.Target.Object == hit.Object.Id)
                ? (state.Reach, new MaterialTarget.Surfaces(state.Targets) { Faces = state.Bench.Faces })
                : (face ? Reach.Faces : hit.Piece.Within.IsEmpty ? Reach.Objects : Reach.Block,
                    new MaterialTarget.Surfaces(new SurfaceTarget(hit.Object.Id, face ? hit.Face : ComponentIndex.Unset)) { Faces = state.Bench.Faces });

        MaterialPlacement At(FaceHit hit) => ((MaterialPlacement)(shape is TextureMappingType.MeshMappingPrimitive ? new UnfoldedPlacement() : new MappedPlacement(shape)) with {
            Frame = hit.Plane.IfNone(hit.Frame),
            Width = state.Appearance.Bind(static held => held.Repeat)
                || Some(Quantities.From(hit.Object.Geometry.GetBoundingBox(accurate: false).Diagonal.Length, state.Units.Length)),
        }).Aligned();

        IO<Unit> Show(FaceHit hit, MaterialPlacement placement) {
            (Reach reach, MaterialTarget target) = On(hit);
            return state.Bring(bench => bench with { Aimed = Some((reach, target, Some(placement))) });
        }

        IO<Unit> rested = state.Bring(static bench => bench with { Aimed = None });
        return StudioPanel.Interface.Prompted(state.Document,
            from picked in Prompt.Of(face ? "Pick a face for the material" : "Pick an object for the material", new PointRequest().OnFaces(Accept)
                .OnMouseMove((PointPick pick) => pick.Face.Match(Some: hit => Show(hit, At(hit)), None: () => rested))
                .Previewed(pick => pick.Face.Map(hit => At(hit).Outline(state.Units)).IfNone(Widget.Empty))).Ask(state.Document)
            from hit in IO.lift(picked.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
            from placement in Sized(state, At(hit), next => Show(hit, next))
            from placed in state.Assign(state.Shown, On(hit).Target, Some(placement))
            select unit).Ensuring(rested).OnMainThread;
    }

    private static IO<MaterialPlacement> Sized(StudioState state, MaterialPlacement start, Func<MaterialPlacement, IO<Unit>> show) {
        Option<MaterialPlacement> To(Point3d point) => start.Spanning(point, state.Units.Length, state.Units.Tolerances.Absolute);
        return (state.Bench.SizesAtPick && start.IsMeasured) switch {
            true => Prompt.Of("Pick the far end of one repeat, or press Enter for the current size", new PointRequest {
                Base = Some(start.Frame.Origin),
                Default = start.Width.Map(width => start.Frame.PointAt(Quantities.As(width, state.Units.Length), 0d)),
                Guide = new Guide { Constraint = Some<GuideConstraint>(start.Frame), ProjectsSnaps = true },
            }.OnMouseMove((PointPick pick) => To(pick.Point).Map(show).IfNone(unitIO)).Previewed(pick => To(pick.Point).Map(placement => placement.Outline(state.Units)).IfNone(Widget.Empty)), pick => IO.lift(() => To(pick.Point).ToFin(Fault.Of(RhinoReason.OutOfRange, pick.Point)))).Ask(state.Document),
            false => IO.pure(start),
        };
    }
}
