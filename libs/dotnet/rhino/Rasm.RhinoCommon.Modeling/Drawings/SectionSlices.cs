using System.Collections.Generic;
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

    protected override IEnumerable<IDisposable> Owned => base.Owned.Concat(Slices.Bind(static slice => slice.Pieces).Choose(static row => row.Piece.Attributes));
}

public sealed record SectionSlices(FrameArray Planes, Func<Station, double> Thickness) : IOperation<(RhinoDoc Document, ObjectTarget Target), SectionSliceShapes> {
    public Func<Station, string> Name { get; init; } = static _ => "";

    // --- [RUN]

    public IO<SectionSliceShapes> Run(RhinoDoc doc, ObjectTarget target)
        => Tolerances.Read(doc).Bind(tolerances => Run(tolerances, (doc, target)));

    public IO<SectionSliceShapes> Run(Conditions conditions, (RhinoDoc Document, ObjectTarget Target) subject)
        => (from token in cancelToken
            from active in token.Active
            from stations in IO.lift(() => Planes.Stations(conditions.Tolerances))
            from sized in IO.lift(() => Calls.Each(stations, (station, index) => {
                double thickness = Thickness(station);
                return Fault.Unless(thickness is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, thickness, index)
                    .Map(_ => (Station: station, Thickness: thickness, Index: index, Name: Name(station)));
            }))
            from objects in subject.Target.In(subject.Document)
            from slices in sized.MapM(row => SliceAt(row.Station, row.Thickness, row.Name, objects,
                conditions.Part(row.Index, sized.Count), token))
            from complete in sized.IsEmpty ? conditions.Report(1d, token) : token.Active
            select new SectionSliceShapes(slices)).BracketFail().OnMainThread;

    private static IO<SectionSlice> SliceAt(Station station, double thickness, string name, Seq<RhinoObject> objects, Conditions conditions,
        CancellationToken token)
        => from cuts in objects.Map(static (source, index) => (Source: source, Index: index)).MapM(item =>
               from pieces in Captured(item.Source, station.Frame, name, thickness, conditions.Tolerances.Absolute, token)
               from reported in conditions.Report((item.Index + 1d) / objects.Count, token)
               select pieces)
           from completed in objects.IsEmpty ? conditions.Report(1d, token) : token.Active
           select new SectionSlice(station, thickness, cuts.Flatten().Strict());

    private static IO<Seq<(Guid ObjectId, GeometryPair Piece)>> Captured(RhinoObject source, Plane plane, string name, double thickness, double tolerance,
        CancellationToken token)
        => from active in token.Active
           from made in Scopes.Captured(() => (Geometry: source.CreateSlices(plane, name, thickness, tolerance, out ObjectAttributes[] attributes), Attributes: attributes),
               static owned => [.. owned.Geometry ?? [], .. owned.Attributes ?? []])
           from complete in token.Active
           from pieces in IO.lift(Conversions.Required(made.Geometry, subject: source.Id))
           from attributes in IO.lift(Conversions.Required(made.Attributes, subject: source.Id))
           from count in IO.lift(Fault.Unless(pieces.Length == attributes.Length, RhinoReason.Mismatched, (source.Id, pieces.Length, attributes.Length)))
           from paired in IO.lift(() => Calls.Each(toSeq(pieces), (geometry, index) =>
               from valid in Fault.Unless(geometry is { IsValid: true } && attributes[index] is { IsValid: true }, RhinoReason.Invalid, source.Id, index)
               select (source.Id, new GeometryPair(geometry, Some(attributes[index])))))
           select paired;
}
