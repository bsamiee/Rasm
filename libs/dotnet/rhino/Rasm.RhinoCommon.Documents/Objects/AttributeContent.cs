using System.IO.Hashing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Digests;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AttributeContent {
    internal static bool SameManaged(ObjectAttributes left, ObjectAttributes right) {
        using Linetype? leftLinetype = left.GetCustomLinetype();
        using Linetype? rightLinetype = right.GetCustomLinetype();
        using SectionStyle? leftSection = left.GetCustomSectionStyle();
        using SectionStyle? rightSection = right.GetCustomSectionStyle();
        using MeshingParameters? leftMesh = left.CustomMeshingParameters;
        using MeshingParameters? rightMesh = right.CustomMeshingParameters;
        bool leftHasActive = left.GetActiveInViewportOverrides(out Guid[]? leftActiveIds, out bool leftActive);
        bool rightHasActive = right.GetActiveInViewportOverrides(out Guid[]? rightActiveIds, out bool rightActive);
        return left.ObjectId == right.ObjectId
            && ComponentContent.SameText(left.Name, right.Name)
            && ComponentContent.SameText(left.Url, right.Url)
            && left.LayerIndex == right.LayerIndex
            && left.LinetypeIndex == right.LinetypeIndex
            && left.MaterialIndex == right.MaterialIndex
            && left.SectionStyleIndex == right.SectionStyleIndex
            && left.DisplayOrder == right.DisplayOrder
            && left.WireDensity == right.WireDensity
            && left.ViewportId == right.ViewportId
            && left.MarkupId == right.MarkupId
            && left.Mode == right.Mode
            && left.Visible == right.Visible
            && left.CastsShadows == right.CastsShadows
            && left.ReceivesShadows == right.ReceivesShadows
            && left.Space == right.Space
            && left.ColorSource == right.ColorSource
            && left.PlotColorSource == right.PlotColorSource
            && left.PlotWeightSource == right.PlotWeightSource
            && left.MaterialSource == right.MaterialSource
            && left.LinetypeSource == right.LinetypeSource
            && left.SectionAttributesSource == right.SectionAttributesSource
            && left.ObjectDecoration == right.ObjectDecoration
            && left.ClippingPlaneLabelStyle == right.ClippingPlaneLabelStyle
            && ComponentContent.SameColor(left.ObjectColor, right.ObjectColor)
            && ComponentContent.SameColor(left.PlotColor, right.PlotColor)
            && ComponentContent.SameDouble(left.PlotWeight, right.PlotWeight)
            && ComponentContent.SameDouble(left.LinetypePatternScale, right.LinetypePatternScale)
            && ComponentContent.SameColor(left.HatchBackgroundFillColor, right.HatchBackgroundFillColor)
            && ComponentContent.SameColor(left.HatchBackgroundFillPrintColor, right.HatchBackgroundFillPrintColor)
            && left.HatchBoundaryVisible == right.HatchBoundaryVisible
            && ComponentContent.SameColor(left.HatchBoundaryColor, right.HatchBoundaryColor)
            && ComponentContent.SameColor(left.HatchBoundaryPlotColor, right.HatchBoundaryPlotColor)
            && left.HatchBoundaryColorSource == right.HatchBoundaryColorSource
            && left.HatchBoundaryPlotColorSource == right.HatchBoundaryPlotColorSource
            && ComponentContent.SameDouble(left.HatchBoundaryPlotWeightMillimeters, right.HatchBoundaryPlotWeightMillimeters)
            && left.DetailBackgroundVisible == right.DetailBackgroundVisible
            && (Seq(Guid.Empty) + ComponentContent.OpenViewportIds()).ForAll(viewport =>
                left.HasDisplayModeOverride(viewport) == right.HasDisplayModeOverride(viewport)
                && (!left.HasDisplayModeOverride(viewport) || left.GetDisplayModeOverride(viewport) == right.GetDisplayModeOverride(viewport)))
            && left.EnableCustomMeshingParameters == right.EnableCustomMeshingParameters
            && SamePlane(left.ObjectFrame(), right.ObjectFrame())
            && (left.GetGroupList() ?? []).AsSpan().SequenceEqual((right.GetGroupList() ?? []).AsSpan())
            && SameGuidSet(left.GetHideInDetailOverrides(), right.GetHideInDetailOverrides())
            && leftHasActive == rightHasActive
            && (!leftHasActive || (leftActive == rightActive && SameGuidSet(leftActiveIds, rightActiveIds)))
            && ((leftLinetype is null && rightLinetype is null) || (leftLinetype is not null && rightLinetype is not null && ComponentContent.LinetypeSame(leftLinetype, rightLinetype)))
            && ((leftSection is null && rightSection is null) || (leftSection is not null && rightSection is not null && ComponentContent.SectionStyleSame(leftSection, rightSection)))
            && ((leftMesh is null && rightMesh is null) || (leftMesh is not null && rightMesh is not null && leftMesh.Equals(rightMesh)))
            && DecalCrcs(left) == DecalCrcs(right)
            && MaterialRefRows(left) == MaterialRefRows(right)
            && ComponentContent.UserStringsSame(left.UserStringCount, right.UserStringCount, left.GetUserStrings, right.GetUserStrings)
            && ComponentContent.UserDataSame(left, right);

        static bool SameGuidSet(Guid[]? a, Guid[]? b)
            => (a ?? []).Order().SequenceEqual((b ?? []).Order());

        static bool SamePlane(Plane a, Plane b)
            => a.IsValid == b.IsValid && (!a.IsValid || (
                ComponentContent.SameDouble(a.Origin.X, b.Origin.X) && ComponentContent.SameDouble(a.Origin.Y, b.Origin.Y) && ComponentContent.SameDouble(a.Origin.Z, b.Origin.Z)
                && ComponentContent.SameDouble(a.XAxis.X, b.XAxis.X) && ComponentContent.SameDouble(a.XAxis.Y, b.XAxis.Y) && ComponentContent.SameDouble(a.XAxis.Z, b.XAxis.Z)
                && ComponentContent.SameDouble(a.YAxis.X, b.YAxis.X) && ComponentContent.SameDouble(a.YAxis.Y, b.YAxis.Y) && ComponentContent.SameDouble(a.YAxis.Z, b.YAxis.Z)));
    }

    internal static UInt128 HashManaged(ObjectAttributes attributes)
        => ContentKeys.Of(nameof(ObjectAttributes), hash => {
            using Linetype? customLinetype = attributes.GetCustomLinetype();
            using SectionStyle? customSection = attributes.GetCustomSectionStyle();
            using MeshingParameters? customMesh = attributes.CustomMeshingParameters;
            bool hasActive = attributes.GetActiveInViewportOverrides(out Guid[]? activeIds, out bool active);
            Plane frame = attributes.ObjectFrame();
            XxHash128 head = ComponentContent.AppendText(ComponentContent.AppendText(hash.Id(attributes.ObjectId), attributes.Name), attributes.Url)
                .Integer(attributes.LayerIndex).Integer(attributes.LinetypeIndex).Integer(attributes.MaterialIndex).Integer(attributes.SectionStyleIndex)
                .Integer(attributes.DisplayOrder).Integer(attributes.WireDensity).Id(attributes.ViewportId).Id(attributes.MarkupId)
                .Integer((int)attributes.Mode).Integer(Convert.ToInt32(attributes.Visible))
                .Integer(Convert.ToInt32(attributes.CastsShadows)).Integer(Convert.ToInt32(attributes.ReceivesShadows))
                .Integer((int)attributes.Space).Integer((int)attributes.ColorSource).Integer((int)attributes.PlotColorSource)
                .Integer((int)attributes.PlotWeightSource).Integer((int)attributes.MaterialSource).Integer((int)attributes.LinetypeSource)
                .Integer((int)attributes.SectionAttributesSource).Integer((int)attributes.ObjectDecoration).Integer((int)attributes.ClippingPlaneLabelStyle)
                .Integer(attributes.ObjectColor.ToArgb()).Integer(attributes.PlotColor.ToArgb()).Number(attributes.PlotWeight)
                .Number(attributes.LinetypePatternScale).Integer(attributes.HatchBackgroundFillColor.ToArgb()).Integer(attributes.HatchBackgroundFillPrintColor.ToArgb())
                .Integer(Convert.ToInt32(attributes.HatchBoundaryVisible)).Integer(attributes.HatchBoundaryColor.ToArgb()).Integer(attributes.HatchBoundaryPlotColor.ToArgb())
                .Integer((int)attributes.HatchBoundaryColorSource).Integer((int)attributes.HatchBoundaryPlotColorSource)
                .Number(attributes.HatchBoundaryPlotWeightMillimeters).Integer(Convert.ToInt32(attributes.DetailBackgroundVisible))
                .Rows((Seq(Guid.Empty) + ComponentContent.OpenViewportIds()).Filter(attributes.HasDisplayModeOverride).Strict(),
                    (held, viewport) => held.Id(viewport).Id(attributes.GetDisplayModeOverride(viewport)))
                .Integer(Convert.ToInt32(attributes.EnableCustomMeshingParameters))
                .Rows(toSeq(attributes.GetGroupList() ?? []), static (held, group) => held.Integer(group))
                .Rows(toSeq((attributes.GetHideInDetailOverrides() ?? []).Order()), static (held, id) => held.Id(id))
                .Integer(Convert.ToInt32(hasActive))
                .Integer(Convert.ToInt32(hasActive && active))
                .Rows(hasActive ? toSeq((activeIds ?? []).Order()) : Seq<Guid>(), static (held, id) => held.Id(id))
                .Rows(DecalCrcs(attributes), static (held, crc) => held.Integer(crc))
                .Rows(MaterialRefRows(attributes), static (held, row) => held.Id(row.PlugIn).Id(row.Front).Id(row.Back)
                    .Integer((int)row.Source).Integer(row.FrontIndex).Integer(row.BackIndex));
            XxHash128 framed = frame.IsValid
                ? head.Integer(1).Number(frame.Origin.X).Number(frame.Origin.Y).Number(frame.Origin.Z)
                    .Number(frame.XAxis.X).Number(frame.XAxis.Y).Number(frame.XAxis.Z)
                    .Number(frame.YAxis.X).Number(frame.YAxis.Y).Number(frame.YAxis.Z)
                : head.Integer(0);
            XxHash128 lined = customLinetype is null ? framed.Integer(0) : ComponentContent.AppendLinetype(framed.Integer(1), customLinetype);
            XxHash128 sectioned = customSection is null ? lined.Integer(0) : ComponentContent.AppendSectionStyle(lined.Integer(1), customSection);
            XxHash128 meshed = customMesh is null
                ? sectioned.Integer(0)
                : sectioned.Integer(1).Number(customMesh.Tolerance).Number(customMesh.RelativeTolerance).Number(customMesh.MinimumTolerance)
                    .Number(customMesh.MinimumEdgeLength).Number(customMesh.MaximumEdgeLength).Number(customMesh.GridAspectRatio)
                    .Number(customMesh.GridAngle).Number(customMesh.GridAmplification).Number(customMesh.RefineAngle)
                    .Integer(customMesh.GridMinCount).Integer(customMesh.GridMaxCount).Integer((int)customMesh.TextureRange)
                    .Integer(Convert.ToInt32(customMesh.JaggedSeams)).Integer(Convert.ToInt32(customMesh.RefineGrid))
                    .Integer(Convert.ToInt32(customMesh.SimplePlanes)).Integer(Convert.ToInt32(customMesh.ComputeCurvature))
                    .Integer(Convert.ToInt32(customMesh.ClosedObjectPostProcess)).Integer(Convert.ToInt32(customMesh.DoublePrecision));
            return ComponentContent.AppendUserData(ComponentContent.AppendUserStrings(meshed, attributes.UserStringCount, attributes.GetUserStrings), attributes);
        });

    private static Seq<int> DecalCrcs(ObjectAttributes attributes)
        => toSeq(attributes.Decals).Map(static decal => {
            using Decal held = decal;
            return held.CRC;
        }).Strict();

    private static Seq<(Guid PlugIn, Guid Front, Guid Back, ObjectMaterialSource Source, int FrontIndex, int BackIndex)> MaterialRefRows(ObjectAttributes attributes)
        => toSeq(attributes.MaterialRefs.Select(static entry => {
            using MaterialRef held = entry.Value;
            return (PlugIn: held.PlugInId, Front: held.FrontFaceMaterialId, Back: held.BackFaceMaterialId,
                Source: held.MaterialSource, FrontIndex: held.FrontFaceMaterialIndex, BackIndex: held.BackFaceMaterialIndex);
        }).OrderBy(static row => row.PlugIn)).Strict();

}
