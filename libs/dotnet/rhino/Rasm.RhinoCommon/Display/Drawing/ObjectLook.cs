using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SelectionFilter {
    Any = (int)rhino_selection_scope.any,
    Selected = (int)rhino_selection_scope.selected,
    SelectedIncludingSubobjects = (int)rhino_selection_scope.selected_including_subobjects,
    Unselected = (int)rhino_selection_scope.unselected,
}

[Flags]
public enum WireframeLines {
    None = (int)rhino_wireframe_lines.none,
    Edges = (int)rhino_wireframe_lines.edges,
    Boundary = (int)rhino_wireframe_lines.boundary,
    NonManifold = (int)rhino_wireframe_lines.nonmanifold,
    Isocurves = (int)rhino_wireframe_lines.isocurves,
    MeshWires = (int)rhino_wireframe_lines.mesh_wires,
    SmoothSubD = (int)rhino_wireframe_lines.smooth_subd,
    TangentEdges = (int)rhino_wireframe_lines.tangent_edges,
    TangentSeams = (int)rhino_wireframe_lines.tangent_seams,
}

public sealed record ObjectScope {
    public ObjectType Geometry { get; init; } = ObjectType.AnyObject;
    public SelectionFilter Selection { get; init; }
    public Seq<Guid> Objects { get; init; }

    internal Func<RhinoObject, bool> Compile() {
        FrozenSet<Guid> ids = Objects.ToFrozenSet();
        return found => (Geometry is ObjectType.AnyObject || (found.ObjectType & Geometry) is not ObjectType.None)
            && (ids.Count is 0 || ids.Contains(found.Id)) && MatchesSelection(found);
    }

    internal void ApplyTo(DisplayConduit conduit) {
        conduit.GeometryFilter = Geometry;
        conduit.SetSelectionFilter(Selection is SelectionFilter.Selected or SelectionFilter.SelectedIncludingSubobjects,
            checkSubObjects: Selection is SelectionFilter.SelectedIncludingSubobjects);
        conduit.SetObjectIdFilter(Objects);
    }

    internal bool MatchesSelection(RhinoObject found)
        => Selection switch {
            SelectionFilter.Any => true,
            SelectionFilter.Selected => found.IsSelected(checkSubObjects: false) is not 0,
            SelectionFilter.SelectedIncludingSubobjects => found.IsSelected(checkSubObjects: true) is not 0,
            SelectionFilter.Unselected => found.IsSelected(checkSubObjects: true) is 0,
        };
}

public sealed record ObjectWireframe(Color Color) {
    public int Width { get; init; } = 1;
    public Fraction FaceOpacity { get; init; }
    public Option<WireframeLines> Lines { get; init; }
}

public sealed record ObjectLook(ObjectScope Scope) {
    public bool Hidden { get; init; }
    public Option<Transform> Motion { get; init; }
    public Option<Material> Material { get; init; }
    public Option<Fraction> Transparency { get; init; }
    public Option<ObjectWireframe> Wireframe { get; init; }
    public Option<Color> Tint { get; init; }
    public Option<(Color Toward, Fraction Amount)> Fade { get; init; }
    public Option<(Fraction Strength, double Width)> Hatch { get; init; }
    public Option<Color> EdgeColor { get; init; }
    public Option<Color> SilhouetteColor { get; init; }

    internal unsafe Seq<rhino_look_effect> Effects => Seq(
        Conversions.Present(Hidden, new rhino_look_effect { kind = rhino_look_kind.hidden }),
        Motion.Map(static motion => new rhino_look_effect { kind = rhino_look_kind.placed, data = new() { pose = motion } }),
        Material.Map(static material => new rhino_look_effect { kind = rhino_look_kind.shaded, data = new() { material = (void*)ConstPointer(material) } }),
        Transparency.Map(static amount => new rhino_look_effect { kind = rhino_look_kind.dithered, data = new() { dither = (float)amount } }),
        Wireframe.Map(static wireframe => new rhino_look_effect {
            kind = rhino_look_kind.wireframe,
            data = new() {
                wireframe = new() {
                    wire = Native.Argb(wireframe.Color), width = wireframe.Width, face_opacity = (float)wireframe.FaceOpacity,
                    lines = (rhino_wireframe_lines)wireframe.Lines.IfNone(WireframeLines.None), override_lines = wireframe.Lines.IsSome,
                },
            },
        }),
        Colored(Tint, rhino_look_kind.tinted), Colored(EdgeColor, rhino_look_kind.edged), Colored(SilhouetteColor, rhino_look_kind.outlined),
        Fade.Map(static fade => new rhino_look_effect {
            kind = rhino_look_kind.faded, data = new() { fade = new() { toward = Native.Argb(fade.Toward), amount = (float)fade.Amount } },
        }),
        Hatch.Map(static hatch => new rhino_look_effect {
            kind = rhino_look_kind.hatched, data = new() { hatch = new() { strength = (float)hatch.Strength, width = (float)hatch.Width } },
        })).Somes().Strict();

    private static Option<rhino_look_effect> Colored(Option<Color> stated, rhino_look_kind kind)
        => stated.Map(color => new rhino_look_effect { kind = kind, data = new() { color = Native.Argb(color) } });

    internal static unsafe T Rows<T>(Seq<ObjectLook> looks, Func<ReadOnlySpan<rhino_object_look>, T> written) {
        Seq<(ObjectScope Scope, Seq<rhino_look_effect> Effects)> stated = looks.Map(static look => (look.Scope, look.Effects)).Strict();
        Guid[] objects = [.. stated.Bind(static look => look.Scope.Objects)];
        rhino_look_effect[] effects = [.. stated.Bind(static look => look.Effects)];
        fixed (Guid* ids = objects)
        fixed (rhino_look_effect* entries = effects) {
            (nint firstObject, nint firstEffect) = ((nint)ids, (nint)entries);
            rhino_object_look[] rows = [.. stated.Zip(
                stated.Scan((Object: 0, Effect: 0), static (at, look) => (at.Object + look.Scope.Objects.Count, at.Effect + look.Effects.Count)),
                (look, at) => new rhino_object_look {
                    scope = new() {
                        objects = (Guid*)firstObject + at.Object,
                        count = (nuint)look.Scope.Objects.Count,
                        geometry = look.Scope.Geometry,
                        selection = (rhino_selection_scope)look.Scope.Selection,
                    },
                    effects = (rhino_look_effect*)firstEffect + at.Effect,
                    effect_count = (nuint)look.Effects.Count,
                })];
            T result = written(rows);
            GC.KeepAlive(looks);
            return result;
        }
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint ConstPointer(CommonObject value);
}
