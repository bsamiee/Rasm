using System.Drawing;
using Rasm.Imaging;
using Rasm.Imaging.Materials;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.Display;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class DesignedMaterial<TSelf> : DefinedMaterial<TSelf, MaterialDesign>
    where TSelf : DesignedMaterial<TSelf>, IDefined<ContentDefinition<MaterialDesign>> {
    private const string Design = "design";

    public static ContentDefinition<MaterialDesign> Designed(string caption, string help, IconResource icon, MaterialDesign design, TimeProvider clock)
        => new(caption, help, icon, design) {
            Fields = [ContentField.Whole<MaterialDesign, string>(Design)],
            Form = [Seq(MaterialForm.Steps).In(clock, ContentDefinition<MaterialDesign>.Selected)],
        };

    // --- [PARAMETERS]

    public sealed override object? GetParameter(string parameterName)
        => (from held in Binding.State.Control(parameterName)
            from lanes in Binding.State.Lanes(held.Step, held.Path, held.Parameter)
            select Shown(held.Parameter, lanes)).IfNone(() => base.GetParameter(parameterName)!);

    public sealed override bool SetParameter(string parameterName, object value)
        => Binding.State.Control(parameterName).Match(
            Some: held => Lanes(held.Parameter, value is Variant variant ? variant.AsObject() : value)
                .Bind(lanes => Binding.State.Edit(parameterName, MaterialForm.Stated(held.Parameter, lanes)))
                .Match(Succ: next => base.SetParameter(Design, next.To()), Fail: static _ => false),
            None: () => base.SetParameter(parameterName, value));

    private static object Shown(MaterialParameter parameter, Arr<double> lanes)
        => (parameter, lanes) switch {
            ({ Color: true }, _) => new Unicolour(ColourSpace.RgbLinear, lanes[0], lanes[1], lanes[2]).Rgb is var color
                ? new Color4f((float)color.R, (float)color.G, (float)color.B, lanes.Count > 3 ? (float)lanes[3] : 1f) : default,
            ({ Cases.IsEmpty: false }, _) => toSeq(parameter.Cases).Find(held => held.Value == lanes[0]).Map(held => MaterialDesign.Named(parameter, held)).IfNone(""),
            (_, { Count: 1 }) => lanes[0],
            (_, { Count: 2 }) => new Vector2d(lanes[0], lanes[1]),
            (_, { Count: 3 }) => new Vector3d(lanes[0], lanes[1], lanes[2]),
            _ => new Point4d(lanes[0], lanes[1], lanes[2], lanes[3]),
        };

    private static Fin<Arr<double>> Lanes(MaterialParameter parameter, object? value) {
        Fin<Arr<double>> lanes = value switch {
            string name => toSeq(parameter.Cases).Find(held => string.Equals(MaterialDesign.Named(parameter, held), name, StringComparison.Ordinal)).Map(static held => toArr([(double)held.Value])).ToFin(Fault.Of(ImagingReason.Missing, name)),
            Color color => Lanes(parameter, new Color4f(color)),
            Color4f color => new Unicolour(ColourSpace.Rgb, color.R, color.G, color.B).RgbLinear is var linear ? toArr([linear.R, linear.G, linear.B, .. parameter.Lanes > 3 ? Seq((double)color.A) : []]) : default,
            Vector2d vector => toArr([vector.X, vector.Y]),
            Vector3d vector => toArr([vector.X, vector.Y, vector.Z]),
            Point4d point => toArr([point.X, point.Y, point.Z, point.W]),
            _ => Conversions.Cast<double>(value, parameter.Path).Map(static number => toArr([number])),
        };
        return lanes.Bind(held => Fault.Unless(held.Count == parameter.Lanes && held.ForAll(lane => parameter.Least.ForAll(least => lane >= least) && parameter.Most.ForAll(most => lane <= most)),
            ImagingReason.Range, (parameter.Path, held)).Map(_ => held));
    }
}
