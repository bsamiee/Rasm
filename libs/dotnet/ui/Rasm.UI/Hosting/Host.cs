using System.Globalization;
using System.Numerics;
using Rasm.UI.Automation;
using Rasm.UI.Input;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Hosting;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Visibility {
    public static readonly Visibility Hidden = new(drawn: false, hasKeyFocus: false);
    public static readonly Visibility Shown = new(drawn: true, hasKeyFocus: false);
    public static readonly Visibility Active = new(drawn: true, hasKeyFocus: true);

    public bool Drawn { get; }
    public bool HasKeyFocus { get; }

    public static Visibility Of(bool shown, bool hasKeyFocus) => !shown ? Hidden : hasKeyFocus ? Active : Shown;
}

[SmartEnum]
public sealed partial class Blending {
    public static readonly Blending WithinWindow = new(static _ => true);
    public static readonly Blending BehindWindow = new(static overSlot => !overSlot);
    public static readonly Blending Raster = new(static _ => false);

    [UseDelegateFromConstructor]
    internal partial bool Native(bool overSlot);
}

public sealed record Host(SKSize Size, Theme Theme, Visibility Visibility, StyleRole Root, CultureInfo Culture) {
    private readonly Option<bool> _cycles;

    public bool Cycles { get => _cycles.IfNone(Root == StyleRole.Window); init => _cycles = value; }
    public Blending Blending { get; init; } = Blending.Raster;
    public Factor Headroom { get; init; } = Factor.Unit;
}

public sealed record SceneBackend(
    SKImageInfo Format,
    Func<SKImageInfo, Fin<SKSurface>> Allocated,
    Func<Seq<SKRectI>, IO<Unit>> Invalidated,
    Func<Func<NodaTime.Duration, IO<Unit>>, IO<Func<bool, IO<Unit>>>> DisplayLinked) {
    public Func<Mount, IO<Unit>> Applied { get; init; } = static _ => IO.pure(unit);
    public Option<Func<Transfer, SKPoint, IO<Unit>>> Lifted { get; init; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record Hosted {
    public required Seq<Key> Path { get; init; }
    public required SKRect Frame { get; init; }
    public required SKRect Clip { get; init; }

    public sealed record Slot(Option<View.Text> Entry) : Hosted {
        public SKRectI ClipRect => SKRectI.Ceiling(Clip, outwards: true);
        public SKRectI ControlRect => SKRectI.Round(SKRect.Create(Frame.Location - ClipRect.Location, Frame.Size));
    }

    public sealed record Backdrop(Corners Corners, bool Clear, Option<SKColorF> Tint) : Hosted {
        public float Spacing { get; init; }
    }

    public sealed record Popup(Corners Corners) : Hosted;
}

public sealed record PlacedControls<TControl>(
    Func<Hosted.Slot, Option<AutomationElement>, IO<TControl>> Added,
    Func<TControl, Hosted.Slot, IO<TControl>> Moved,
    Func<TControl, IO<Unit>> Removed) where TControl : notnull {
    public HashMap<Seq<Key>, (Hosted.Slot Slot, TControl Control)> Controls { get; private init; }

    public IO<Unit> Released => Controls.Values.ToSeq().Iter(held => Removed(held.Control)).As();

    public IO<PlacedControls<TControl>> Reconciled(Mount mount) {
        Seq<Hosted.Slot> wanted = toSeq(mount.Hosted.OfType<Hosted.Slot>()).Strict();
        HashSet<Seq<Key>> kept = toHashSet(wanted.Map(static slot => slot.Path));
        return from removed in toSeq(Controls.AsIterable()).Filter(held => !kept.Contains(held.Key)).TraverseM(held => Removed(held.Value.Control)).As()
               from placed in wanted.TraverseM(slot => Controls.Find(slot.Path).Match(
                   Some: held => held.Slot == slot ? IO.pure(held) : Moved(held.Control, slot).Map(control => (Slot: slot, Control: control)),
                   None: () => Added(slot, mount.Elements.Find(slot.Path)).Map(control => (Slot: slot, Control: control)))).As()
               select this with { Controls = toHashMap(placed.Map(static held => (held.Slot.Path, held))) };
    }
}
