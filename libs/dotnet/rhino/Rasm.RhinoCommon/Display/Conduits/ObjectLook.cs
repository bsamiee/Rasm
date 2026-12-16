using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SelectionScope {
    Any = (int)rhino_selection_scope.any,
    Selected = (int)rhino_selection_scope.selected,
    SelectedIncludingSubobjects = (int)rhino_selection_scope.selected_including_subobjects,
    Unselected = (int)rhino_selection_scope.unselected,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ObjectScope {
    public ObjectType Geometry { get; init; } = ObjectType.AnyObject;
    public SelectionScope Selection { get; init; }
    public Seq<Guid> Objects { get; init; }

    internal Func<RhinoObject, bool> Predicate {
        get {
            FrozenSet<Guid> ids = Objects.ToFrozenSet();
            return found => (Geometry is ObjectType.AnyObject || (found.ObjectType & Geometry) is not ObjectType.None)
                && (ids.Count == 0 || ids.Contains(found.Id)) && Accepts(found);
        }
    }

    internal bool Accepts(RhinoObject found)
        => Selection switch {
            SelectionScope.Any => true,
            SelectionScope.Selected => found.IsSelected(checkSubObjects: false) is not 0,
            SelectionScope.SelectedIncludingSubobjects => found.IsSelected(checkSubObjects: true) is not 0,
            SelectionScope.Unselected => found.IsSelected(checkSubObjects: true) is 0,
        };
}

public sealed record ObjectLook(ObjectScope Scope, Seq<LookEffect> Effects) {

    // --- [ROWS]

    internal unsafe delegate T Receiver<T>(rhino_object_look* rows, nuint count);

    internal static unsafe T Rows<T>(Seq<ObjectLook> looks, Receiver<T> written) {
        Guid[] objects = [.. looks.Bind(static look => look.Scope.Objects)];
        rhino_look_effect[] effects = [.. looks.Bind(static look => look.Effects).Map(static effect => effect.Row)];
        fixed (Guid* ids = objects)
        fixed (rhino_look_effect* entries = effects) {
            (nint firstObject, nint firstEffect) = ((nint)ids, (nint)entries);
            rhino_object_look[] rows = [.. looks.Zip(
                looks.Scan((Object: 0, Effect: 0), static (at, look) => (at.Object + look.Scope.Objects.Count, at.Effect + look.Effects.Count)),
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
            fixed (rhino_object_look* pinned = rows)
                return written(pinned, (nuint)rows.Length);
        }
    }
}

public closed record LookEffect {
    public sealed record Tinted(Color Color) : LookEffect;
    public sealed record Faded(Color Toward, float Amount) : LookEffect;
    public sealed record Dithered(float Amount) : LookEffect;
    public sealed record Hatched(float Strength, float WidthInPixels) : LookEffect;
    public sealed record Edged(Color Edge, Color Silhouette) : LookEffect;
    public sealed record Placed(Transform Motion) : LookEffect;
    public sealed record Hidden : LookEffect;

    internal rhino_look_effect Row
        => this switch {
            Tinted { Color: var color } => new() { kind = rhino_look_kind.tinted, data = new() { tint = Native.Argb(color) } },
            Faded { Toward: var toward, Amount: var amount } => new() { kind = rhino_look_kind.faded, data = new() { fade = new() { toward = Native.Argb(toward), amount = amount } } },
            Dithered { Amount: var amount } => new() { kind = rhino_look_kind.dithered, data = new() { dither = amount } },
            Hatched { Strength: var strength, WidthInPixels: var width } => new() { kind = rhino_look_kind.hatched, data = new() { hatch = new() { strength = strength, width = width } } },
            Edged { Edge: var edge, Silhouette: var silhouette } => new() { kind = rhino_look_kind.edged, data = new() { edges = new() { edge = Native.Argb(edge), silhouette = Native.Argb(silhouette) } } },
            Placed { Motion: var motion } => new() { kind = rhino_look_kind.placed, data = new() { pose = motion } },
            Hidden => new() { kind = rhino_look_kind.hidden },
        };
}
