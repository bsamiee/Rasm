using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SectionSlice(Station Station, double Thickness, Seq<(Guid ObjectId, GeometryPair Piece)> Pieces);

public sealed record SectionSliceShapes(Seq<SectionSlice> Slices) : Shapes {
    public override Seq<GeometryBase> Geometry => Slices.Bind(static slice => slice.Pieces.Map(static row => row.Piece.Geometry)).Strict();

    protected override void Dispose(bool disposing) {
        if (disposing)
            Slices.Bind(static slice => slice.Pieces).Iter(static row => row.Piece.Attributes.Iter(static attributes => attributes.Dispose()));

        base.Dispose(disposing);
    }
}

public sealed record SectionSlices(FrameArray Planes, Func<Station, double> Thickness) {
    public Func<Station, string> Name { get; init; } = static _ => "";

    // --- [RUN]

    public IO<SectionSliceShapes> Run(RhinoDoc doc, ObjectTarget target)
        => Tolerances.Read(doc).Bind(tolerances => Run(tolerances, doc, target));

    public IO<SectionSliceShapes> Run(Conditions conditions, RhinoDoc doc, ObjectTarget target)
        => (from token in cancelToken
            from active in DrawingProgress.Active(token)
            from stations in IO.lift(() => Planes.Stations(conditions.Tolerances))
            from sized in IO.lift(() => Calls.Each(stations, (station, index) => {
                double thickness = Thickness(station);
                return Fault.Unless(thickness is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, thickness, index)
                    .Map(_ => (Station: station, Thickness: thickness, Index: index, Name: Name(station)));
            }))
            from objects in target.In(doc)
            from slices in sized.MapM(row => SliceAt(row.Station, row.Thickness, row.Name, objects,
                DrawingProgress.Part(conditions, row.Index, sized.Count), token))
            from complete in sized.IsEmpty ? DrawingProgress.Report(conditions, 1d, token) : DrawingProgress.Active(token)
            select new SectionSliceShapes(slices)).BracketFail().OnMainThread;

    private static IO<SectionSlice> SliceAt(Station station, double thickness, string name, Seq<RhinoObject> objects, Conditions conditions,
        CancellationToken token)
        => from cuts in objects.Map(static (source, index) => (Source: source, Index: index)).MapM(item =>
               from pieces in Captured(item.Source, station.Frame, name, thickness, conditions.Tolerances.Absolute, token)
               from reported in DrawingProgress.Report(conditions, (item.Index + 1d) / objects.Count, token)
               select pieces)
           from completed in objects.IsEmpty ? DrawingProgress.Report(conditions, 1d, token) : DrawingProgress.Active(token)
           select new SectionSlice(station, thickness, cuts.Flatten().Strict());

    private static IO<Seq<(Guid ObjectId, GeometryPair Piece)>> Captured(RhinoObject source, Plane plane, string name, double thickness, double tolerance,
        CancellationToken token)
        => from active in DrawingProgress.Active(token)
           from made in Scopes.Acquired(IO.lift(() => (
               Geometry: source.CreateSlices(plane, name, thickness, tolerance, out ObjectAttributes[] attributes), Attributes: attributes)),
               static owned => IO.lift(() => {
                   foreach (GeometryBase geometry in owned.Geometry)
                       geometry?.Dispose();

                   foreach (ObjectAttributes attributes in owned.Attributes)
                       attributes?.Dispose();
               }))
           from complete in DrawingProgress.Active(token)
           from count in IO.lift(Fault.Unless(made.Geometry.Length == made.Attributes.Length, RhinoReason.Mismatched,
               (source.Id, made.Geometry.Length, made.Attributes.Length)))
           from paired in IO.lift(() => Calls.Each(toSeq(made.Geometry), (geometry, index) =>
               from valid in Fault.Unless(geometry is { IsValid: true } && made.Attributes[index] is { IsValid: true }, RhinoReason.Invalid, source.Id, index)
               select (source.Id, new GeometryPair(geometry, Some(made.Attributes[index])))))
           select paired;
}
