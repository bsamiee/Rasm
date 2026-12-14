using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Animation;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.Types.Numeric;
using Grasshopper2.UI;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Toolbar;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using static UnitsNet.Length;

namespace Rasm.Grasshopper.Components;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedComponent : ModularComponent, ICustomIoId, IPinCushion, IAnimatableObject {

    // --- [IDENTITY]

    private Ports? _ports;

    protected DefinedComponent(Nomen nomen) : base(nomen)
        => Optional(GetType().Assembly.GetCustomAttribute<AssemblyTitleAttribute>()).Filter(_ => string.IsNullOrWhiteSpace(nomen.Chapter)).Iter(title => Rename(this, nomen.WithChapter(title.Title)));

    protected DefinedComponent(IReader reader) : base(reader) {
        AddOutputs(new OutputAdder(this));
        _ = _ports?.Restore(reader);
    }

    public Guid CustomIoId => DataTypes.IoId(GetType());

    public IEnumerable<Guid> SupportedPins => _ports?.SupportedPins ?? [];

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_Nomen")]
    private static extern void Rename(DocumentObject target, Nomen nomen);

    // --- [TOPOLOGY]

    protected abstract Func<IDataAccess, Fin<Unit>> Define(Ports ports);

    protected sealed override void AddInputs(ModularInputAdder inputs) => _ports = new Ports(this, Define);

    protected sealed override void AddOutputs(ModularOutputAdder outputs) { }

    public sealed override void VariableParameterMaintenance() => _ports ??= new Ports(this, Define);

    // --- [SOLUTION]

    protected sealed override void Process(IDataAccess access)
        => _ = _ports?.Solve(access) is Fin<Unit>.Fail { Error: var error } ? Reported(access, error) : unit;

    private static Unit Reported(IDataAccess access, Error error)
        => toSeq(error.AsIterable()).Filter(static leaf => !leaf.Is(Errors.Cancelled)).Iter(leaf => {
            access.AddError(leaf.Message, leaf.Inner.Map(static cause => cause.Message).ValueUnsafe());
            Conversions.Present(leaf.IsExceptional, leaf).Iter(static failure => Session.Failed(failure));
        });

    // --- [DISPLAY]

    private Seq<IWidgetDisplay> Widgets => _ports?.Widgets ?? [];

    public sealed override bool DisplayCapable => base.DisplayCapable || !Widgets.IsEmpty;

    public sealed override BoundingBox DisplayBounds() => Widgets.Fold(base.DisplayBounds(), static (box, widget) => BoundingBox.Union(box, widget.Bounds));

    protected sealed override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) {
        base.PopulateDisplay(result, bag, token);
        Widgets.Iter(widget => widget.Published(result, Optional(bag.Rules)));
    }

    // --- [ANIMATION]

    public bool CanAnimate => Widgets.Exists(static widget => widget.Animates);

    public long SuggestedFrameCount(IObjectState start, IObjectState end)
        => (start, end) is (KnobState first, KnobState last)
            ? Session.Run(Knob.All(Widgets).Map(knobs => knobs.Choose(knob =>
                    from low in first.Values.Find(knob.At).Bind(knob.Number)
                    from high in last.Values.Find(knob.At).Bind(knob.Number)
                    select long.Abs(high.Tick - low.Tick) + 1L)
                .Max(0L)), 0L)
            : 0L;

    public IObjectState GetCurrentState(out IObjectState lowest, out IObjectState highest) {
        Seq<Knob> knobs = Session.Run(Knob.All(Widgets), []);
        (lowest, highest) = (
            KnobState.Of(knobs, static knob => knob.Measure.Range is { Low: > double.MinValue and var low } ? low : knob.Value),
            KnobState.Of(knobs, static knob => knob.Measure.Range is { High: < double.MaxValue and var high } ? high : knob.Value));
        return KnobState.Of(knobs, static knob => knob.Value);
    }

    public IObjectState Animate(IObjectState start, IObjectState end, long currentFrame, long totalFrames)
        => Session.Run(
            from posed in (start, end) is (KnobState first, KnobState last)
                ? first.Toward(last, totalFrames switch { > 1 => double.Clamp((double)currentFrame / (totalFrames - 1), 0d, 1d), _ => 0d }) switch {
                    var values => Widgets.MapM(widget => widget.Posed(values)).Map(unit),
                }
                : unitIO
            from knobs in Knob.All(Widgets)
            select (IObjectState)KnobState.Of(knobs, static knob => knob.Value),
            KnobState.Of([], static knob => knob.Value));

    // --- [PANELS]

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        using IDisposable category = panel.BeginCategory(Nomen.Name);
        (_ports?.Rows ?? []).Choose(static row => row()).Iter(row => panel.AddBar(drawCategoryLabels: false, row));
    }
}
