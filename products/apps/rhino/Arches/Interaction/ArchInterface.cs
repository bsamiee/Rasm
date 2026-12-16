using System.Runtime.InteropServices;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Media;
using Rhino;

namespace Arches.Interaction;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchInterface {

    // --- [PANEL]

    public static Property<Arch, ArchType> Type { get; } =
        Property.Of(static (Arch arch) => arch.Shape.Type, static (arch, type) => arch with { Shape = arch.Shape.Following(type) });

    public static Interface<Arch> Definition { get; } = new(new Tool<Arch>(nameof(Arch),
        new Group<Arch>(
            new Field<Arch, ArchType>(Type) {
                Arrangement = new Arrangement.Icons(),
                Face = static (arch, type) => Item.Named(arch, type) with {
                    Section = Item.Named(arch, type.Family).Name,
                    Icon = Icon.Embedded(typeof(Arch).Assembly, type.Key).ToOption(),
                    Note = type.Help,
                },
            },
            Row.Of(static (Arch arch) => arch.Shape.Crown) with { Shown = static arch => toSeq(arch.Shape.Type.Crowns) is { Count: > 1 } },
            Row.Of(static (Arch arch) => arch.Shape.Lobes) with { Shown = static arch => toSeq(arch.Shape.Type.Lobes) is { Count: > 1 } }),
        new Group<Arch>(Row.Of(static (Arch arch) => arch.Rise), Row.Of(static (Arch arch) => arch.Form)),
        new Group<Arch>(
            Row.Of(static (Arch arch) => arch.Body.Voussoirs),
            Row.Of(static (Arch arch) => arch.Body.Ring),
            Row.Of(static (Arch arch) => arch.Body.Depth),
            Row.Of(static (Arch arch) => arch.Body.Keystone) with { Control = ControlForm.Lever },
            Row.Of(static (Arch arch) => arch.Body.Keystone, static stone => stone.Width) with { Shown = static arch => arch.Body.Keystone.IsSome },
            Row.Of(static (Arch arch) => arch.Body.Keystone, static stone => stone.Projection) with { Shown = static arch => arch.Body.Keystone.IsSome }) {
            Shown = static arch => arch.Form == ArchForm.Body,
        }));

    // --- [MODEL]

    public static Widget Model(WidgetState<Arch> arch)
        => new WidgetPart(new Primitive.Path(arch.Of(static state => state.Span.Start), arch.Of(static state => state.Span.End))) { Role = WidgetRole.Guide }
            + Handles.Point(arch.Of(static state => state.Span.Start), arch.Value.Span.Frame)
            + Handles.Point(arch.Of(static state => state.Span.End), arch.Value.Span.Frame)
            + Handles.Along(arch.Of(static state => state.Rise), Left<Ray3d, Curve>(arch.Value.Upright)).Stepped(arch.Of(Type))
            + arch.Value.Form.Switch(
                arch,
                profile: static _ => Widget.Empty,
                body: static held => Handles.Along(held.Of(static state => state.Body.Ring), Left<Ray3d, Curve>(held.Value.Crown))
                        .Stepped(held.Of(static state => state.Body.Voussoirs))
                    + Handles.Along(held.Of(static state => state.Body.Depth), Left<Ray3d, Curve>(held.Value.Outward))
                    + held.Value.Body.Keystone
                        .Map(_ => (Widget)Handles.Along(held.Of(static state => state.Body.Keystone, static stone => stone.Projection), Left<Ray3d, Curve>(held.Value.Extrados)))
                        .IfNone(Widget.Empty))
            + (arch.Held ? Preview(arch.Value) : Widget.Empty);

    public static Widget Preview(Arch arch)
        => new WidgetPart(new Primitive.Built(arch, conditions => new ArchGeometry().Run(conditions, arch).Map(static made => made.Geometry))) { Role = WidgetRole.Preview };

    // --- [HANDLES]

    extension(Handle handle) {
        private Handle Stepped(Bound step) => handle with { Grip = handle.Grip with { Step = Some(step) } };
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[Guid("4792777f-0104-449d-a0f7-e1f0da9a6937")]
public sealed class ArchesPanel(RhinoDoc document) : DefinedPanel<ArchesPanel>(document), IDefined<HostView.Panel> {
    internal static RhinoInterface<Arch> Interface { get; } = new(typeof(ArchesPanel), ArchInterface.Definition, Arch.Definition.Selected) { Clock = ArchesPlugIn.Clock, Model = ArchInterface.Model };

    public static HostView.Panel Definition { get; } = Interface.Panel;
}
