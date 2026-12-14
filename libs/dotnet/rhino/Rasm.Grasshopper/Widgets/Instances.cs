using System.Collections.Generic;
using System.Globalization;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Animation;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Doc;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IWidgetDisplay {
    public BoundingBox Bounds { get; }

    public bool Animates { get; }

    public IO<Seq<Knob>> Knobs { get; }

    public Unit Published(SolutionData result, Option<DisplayRules> rules);

    public IO<Unit> Posed(HashMap<KnobAt, double> values);
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Instance<TState>(object Source, WidgetAddress At, TState State, Option<MetaData> Meta) {
    public Option<Color> Tint { get; init; }
    public WidgetPresence Presence { get; init; } = WidgetPresence.Shown;
}

internal readonly record struct KnobAt(int Display, WidgetAddress At, int Position, int Component);

internal sealed record Knob(KnobAt At, string Caption, MeasureComponent Measure, double Value, Func<Edit<double>, IO<Unit>> Sent) {
    public Option<UiNumber> Number(double value)
        => Measure switch {
            { Format: ValueFormat.Item } => None,
            { Displayed: var range } => Some(new UiNumber(
                    range.Decimals.Map(static decimals => int.Clamp(decimals, UiNumber.MinDecimals, UiNumber.MaxDecimals)).IfNone(static () => UiNumber.Standard().Decimals),
                    decimal.CreateSaturating(Measure.Shown(value)),
                    decimal.CreateSaturating(range.Low),
                    decimal.CreateSaturating(range.High)))
                .Filter(static number => number.HasLowerLimit && number.HasUpperLimit),
        };

    public double Held(decimal shown) => Measure.Held((double)shown);

    public string Text(UiNumber number, decimal value) => Captioned(number.FormatValue(value));

    public string Text(double value)
        => Number(value).Match(Some: number => Text(number, number.Value), None: () => Captioned(Measure.Shown(value).ToString(CultureInfo.InvariantCulture)));

    private string Captioned(string shown) => string.Join(' ', Seq(Caption, shown) + Measure.Displayed.Suffix.ToSeq());

    public static IO<Seq<Knob>> All(Seq<IWidgetDisplay> widgets)
        => widgets.TraverseM(static widget => widget.Knobs).As().Map(static knobs => knobs.Bind(static found => found));
}

[GrasshopperIO.IoId("64770e14-c1f8-4fec-9154-5318d476e9d6")]
internal sealed record KnobState(HashMap<KnobAt, double> Values, string Text) : IObjectState {
    public KnobState(GrasshopperIO.IReader reader) : this(Read(reader), reader.String(nameof(Text))) { }

    public static KnobState Of(Seq<Knob> knobs, Func<Knob, double> value)
        => knobs.Map(knob => (Knob: knob, Value: value(knob))).Strict() switch {
            var shown => new(toHashMap(shown.Map(static entry => (entry.Knob.At, entry.Value))), string.Join(", ", shown.Map(static entry => entry.Knob.Text(entry.Value)))),
        };

    public HashMap<KnobAt, double> Toward(KnobState end, double fraction)
        => Values.Map((at, value) => end.Values.Find(at).Map(last => double.Lerp(value, last, fraction)).IfNone(value));

    public void Store(GrasshopperIO.IWriter writer) {
        Seq<(KnobAt Key, double Value)> pairs = toSeq(Values.AsIterable());
        writer.Integer32Array(nameof(KnobAt.Display), [.. pairs.Map(static pair => pair.Key.Display)]);
        writer.Integer32Array(nameof(KnobAt.At.Twig), [.. pairs.Map(static pair => pair.Key.At.Twig)]);
        writer.Integer32Array(nameof(KnobAt.At.Item), [.. pairs.Map(static pair => pair.Key.At.Item)]);
        writer.Integer32Array(nameof(KnobAt.Position), [.. pairs.Map(static pair => pair.Key.Position)]);
        writer.Integer32Array(nameof(KnobAt.Component), [.. pairs.Map(static pair => pair.Key.Component)]);
        writer.Number64Array(nameof(Values), [.. pairs.Map(static pair => pair.Value)]);
        writer.String(nameof(Text), Text);
    }

    public void Display(Context context, RectangleF bounds, Color background)
        => context.Graphics.DrawAnchoredText(StandardFonts.Mono(), background.Contrast(), Text, TextAnchor.CentreMiddle, bounds.Centre());

    private static HashMap<KnobAt, double> Read(GrasshopperIO.IReader reader)
        => (reader.Integer32Array(nameof(KnobAt.Display)), reader.Integer32Array(nameof(KnobAt.At.Twig)), reader.Integer32Array(nameof(KnobAt.At.Item)),
                reader.Integer32Array(nameof(KnobAt.Position)), reader.Integer32Array(nameof(KnobAt.Component))) switch {
                    var (displays, twigs, items, positions, components) => toHashMap(toSeq(reader.Number64Array(nameof(Values)))
                        .Map((value, at) => (new KnobAt(displays[at], new WidgetAddress(twigs[at], items[at]), positions[at], components[at]), value))),
                };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class WidgetInstances<TState>(
    IDocumentObject owner, int display, Func<WidgetState<TState>, Widget> definition, Func<TState, WidgetPresence> presence, Seq<WidgetInput<TState>> inputs, Func<IParameter, int> index)
    : IWidgetDisplay where TState : notnull {

    // --- [STATE]

    private sealed record Gesture(Ref<Instance<TState>> Cell, TState Pressed, Seq<(AbstractParameter Parameter, ITree Data)> Prior, IO<Unit> Withdrawn);

    private readonly Ref<HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>> _shown = Ref(HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>());
    private readonly Ref<Option<Gesture>> _gesture = Ref(Option<Gesture>.None);
    private readonly Ref<Option<EnvIO>> _scope = Ref(Option<EnvIO>.None);

    public BoundingBox Bounds
        => toSeq(_shown.Value.Values).Fold(BoundingBox.Empty, static (box, slot) => BoundingBox.Union(box, Session.Run(() => slot.Value.Widget.Bounds.RunSafe(), BoundingBox.Empty)));

    public bool Animates => !_shown.Value.IsEmpty && inputs.Exists(static port => !port.Driven);

    private static IO<Unit> Swapped(Ref<Instance<TState>> cell, Func<Instance<TState>, Option<Instance<TState>>> next)
        => atomicIO(() => next(cell.Value).Iter(held => cell.Value = held));

    // --- [SOLUTION]

    public Fin<TState> Read(IDataAccess access, TState state) {
        WidgetAddress at = access.CountOut > 0 && access.AccessOut(0) is Access.Item && access.CoverageOut(0) is var coverage
            ? new WidgetAddress(coverage.TwigIndex, coverage.ItemIndex)
            : new WidgetAddress(0, access.Index);
        return inputs.FoldM(state, (current, port) => port.Read(access, index(port.Parameter), at, current)).As().Map(read => {
            access.CustomData.Add(new Instance<TState>(this, at, read,
                access.CountIn > 0 && access.AccessIn(0) is Access.Item && access.GetIPear(0, out IPear pear) ? Optional(pear?.Meta) : None));
            return read;
        });
    }

    // --- [PUBLICATION]

    public Unit Published(SolutionData result, Option<DisplayRules> rules)
        => OperatingSystem.IsMacOSVersionAtLeast(27) ? Session.Start(Reconciled(result, rules).OnUiThread()) : unit;

    [SupportedOSPlatform("macos")]
    private IO<Unit> Reconciled(SolutionData result, Option<DisplayRules> rules)
        => from open in IO.lift(() => _scope.Value.Filter(_ => owner.State.CurrentId == result.Id))
           from placed in open.Traverse(entered => (Rows(result, rules).Bind(Placed) >> IO.lift(() => {
               owner.Attributes?.InvalidateLayout();
               owner.OnLayoutChanged();
           })).Scoped(entered)).As()
           select unit;

    private IO<Seq<Instance<TState>>> Rows(SolutionData result, Option<DisplayRules> rules)
        => Presented.Map(present => toSeq(result.CustomData.BagContents.OfType<Instance<TState>>())
            .Filter(row => ReferenceEquals(row.Source, this) && !rules.Exists(set => row.Meta.Exists(set.DoesHide)))
            .Map(row => present(row with { Tint = rules.Bind(set => row.Meta.Bind(meta => Conversions.Present(set.DoesTint(meta, out Color tint), tint))) })).Strict());

    [SupportedOSPlatform("macos")]
    private IO<Unit> Placed(Seq<Instance<TState>> rows)
        => from shown in IO.lift(() => _shown.Value)
           let addresses = toHashSet(rows.Map(static row => row.At))
           let absent = toSeq(shown.Keys).Filter(at => !addresses.Contains(at)).Strict()
           from cleared in Products.Each(absent.Map(at => Products.Clear(_shown, at)))
           from forgotten in IO.lift(() => _declared.RemoveRange(absent))
           from placed in Products.Each(rows.Map(row => _shown.Value.Find(row.At).Match(
               Some: slot => Swapped(slot.Value.Cell, current => current == row ? None : Some(row)),
               None: () => Products.Replace(_shown, row.At, Shown(row)).Map(static _ => unit))))
           select unit;

    [SupportedOSPlatform("macos")]
    private IO<(Ref<Instance<TState>> Cell, ShownWidget Widget)> Shown(Instance<TState> row)
        => from cell in IO.lift(() => Ref(row))
           from widget in Hosts.Show(
               new WidgetBinding<TState>(IO.lift(() => cell.Value.State), edit => Edited(cell, edit)) {
                   Follows = true,
                   Changed = Some(Subscriptions.Changed(cell).Signal),
                   Presence = IO.lift(() => cell.Value.Presence),
               },
               definition,
               new WidgetHost.Overlay { Owner = Some(owner.InstanceId) })
           select (cell, widget);

    // --- [DECLARATIONS]

    private readonly AtomHashMap<WidgetAddress, (TState State, UnitsAndTolerances Tolerances, Seq<DeclaredProperty<TState>> Properties)> _declared =
        AtomHashMap<WidgetAddress, (TState State, UnitsAndTolerances Tolerances, Seq<DeclaredProperty<TState>> Properties)>();

    private static IO<UnitsAndTolerances> Tolerances => IO.lift(static () => Conversions.Required(RhinoDoc.ActiveDoc).Map(Space.Model.Read));

    private Seq<DeclaredProperty<TState>> Declarations(Instance<TState> row, UnitsAndTolerances tolerances)
        => _declared.Find(row.At)
            .Filter(held => held.Tolerances == tolerances && EqualityComparer<TState>.Default.Equals(held.State, row.State))
            .Map(static held => held.Properties)
            .IfNone(() => {
                Seq<DeclaredProperty<TState>> properties = Hosts.Declare(row.State, tolerances, definition).Strict();
                _declared.AddOrUpdate(row.At, (row.State, tolerances, properties));
                return properties;
            });

    private IO<Func<Instance<TState>, Instance<TState>>> Presented
        => from tolerances in Tolerances
           from dress in IO.lift(() => {
               Guises guises = owner.Document?.Display.Guises ?? Defaults.UserDefault;
               Seq<WidgetInput<TState>> driven = inputs.Filter(static port => port.Driven).Strict();
               Color standard = inputs.Choose(static port => Optional(port.Parameter.ColourOverride)).Head.Map(static colour => colour.ToEto()).IfNone(guises.Standard.Curves.Colour);
               WidgetStyleSheet selected = owner.Selected && owner.Document?.Display.OnlySelected is false && guises.Selected.Curves.HasColour ? Tinted(guises.Selected.Curves.Colour) : WidgetStyleSheet.Empty;
               bool visible = owner is { Activity: ObjectActivity.Enabled, Document: { State: DocumentState.Active, Display: { Enabled: true } display } }
                   && (display.DrawWires || display.DrawMeshes)
                   && (display.OnlySelected ? owner.Selected : owner.Display is ObjectDisplay.Visible);
               return fun((Instance<TState> row) => presence(row.State) switch {
                   var stated => row with {
                       Presence = stated with {
                           Visible = stated.Visible && visible,
                           Locked = driven.IsEmpty ? stated.Locked : stated.Locked.TryAddRange(Locked(driven, Declarations(row, tolerances))),
                           StyleSheet = Tinted(row.Tint.IfNone(standard)).Combine(stated.StyleSheet).Combine(selected),
                       },
                   },
               });
           })
           select dress;

    private static Seq<int> Locked(Seq<WidgetInput<TState>> driven, Seq<DeclaredProperty<TState>> properties)
        => properties
            .Map(static (property, position) => (Property: property, Position: position))
            .Filter(bound => bound.Property
                .Set(bound.Property.State, bound.Property.Measure.Components.Map((component, at) => bound.Property.Values[at].Equals(component.Range.High) ? component.Range.Low : component.Range.High).ToArray())
                .Match(Succ: next => driven.Exists(port => !port.Same(bound.Property.State, next)), Fail: static _ => false))
            .Map(static bound => bound.Position);

    private static WidgetStyleSheet Tinted(Color colour) => WidgetStyleSheet.Empty.Tinted(new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, colour.R, colour.G, colour.B, colour.A)));

    // --- [KNOBS]

    public IO<Seq<Knob>> Knobs
        => from tolerances in Tolerances
           from slots in IO.lift(() => toSeq(_shown.Value.Values))
           from knobs in slots.TraverseM(slot => Knobbed(slot.Value.Cell, tolerances)).As()
           select knobs.Bind(static found => found);

    private IO<Seq<Knob>> Knobbed(Ref<Instance<TState>> cell, UnitsAndTolerances tolerances)
        => from row in IO.lift(() => cell.Value)
           select Declarations(row, tolerances)
               .Map(static (property, position) => (Property: property, Position: position))
               .Filter(bound => row.Presence.Enabled && !row.Presence.Locked.Contains(bound.Position))
               .Bind(bound => bound.Property.Measure.Components.Map((component, at) => new Knob(
                   new KnobAt(display, row.At, bound.Position, at),
                   bound.Property.Captioned(at),
                   component,
                   bound.Property.Values[at],
                   edit => edit.Switch(
                       (Self: this, Cell: cell, bound.Position, Component: at),
                       changed: static (held, changed) =>
                           from current in Tolerances
                           from property in IO.lift(held.Self.Declarations(held.Cell.Value, current).At(held.Position).ToFin(Fault.Of(RhinoReason.OutOfRange, held.Position)))
                           from edited in held.Self.Edited(held.Cell, new Edit<Func<TState, Fin<TState>>>.Changed(changed.Applies, property.With(held.Component, changed.Value)))
                           select edited,
                       cancel: static (held, _) => held.Self.Edited(held.Cell, new Edit<Func<TState, Fin<TState>>>.Cancel())))));

    public IO<Unit> Posed(HashMap<KnobAt, double> values)
        => from tolerances in Tolerances
           from slots in IO.lift(() => toSeq(_shown.Value.Values))
           from moves in slots.TraverseM(slot => atomicIO(() => (Before: slot.Value.Cell.Value.State, After: slot.Value.Cell.Swap(row => row with {
               State = Declarations(row, tolerances)
                   .Map((property, position) => (Property: property, Values: property.Values.Map((value, at) => values.Find(new KnobAt(display, row.At, position, at)).IfNone(value))))
                   .Filter(static posed => !posed.Values.Equals(posed.Property.Values))
                   .FoldM(row.State, static (state, posed) => posed.Property.Set(state, posed.Values.ToArray())).As()
                   .IfFail(row.State),
           }).State))).As()
           let moved = inputs.Filter(port => !port.Driven && moves.Exists(move => !port.Same(move.Before, move.After))).Strict()
           from written in IO.lift(() => {
               Stored(moved);
               moved.Iter(static port => port.Parameter.Expire());
           })
           select unit;

    // --- [GESTURE]

    private IO<Unit> Edited(Ref<Instance<TState>> cell, Edit<Func<TState, Fin<TState>>> edit)
        => edit.Switch(
            (Self: this, Cell: cell),
            changed: static (at, changed) => at.Self.Changed(at.Cell, changed.Value, changed.Applies),
            cancel: static (at, _) => at.Self.Restored);

    private IO<Unit> Changed(Ref<Instance<TState>> cell, Func<TState, Fin<TState>> change, bool applies)
        => from applied in IO.lift(() => atomic(() =>
            from row in Fin.Succ(cell.Value)
            from next in change(row.State)
            let moved = inputs.Filter(port => !port.Driven && !port.Same(row.State, next)).Strict()
            from swapped in Fin.Succ(moved.IsEmpty ? row : cell.Swap(current => current with { State = next }))
            select (Before: row.State, Moved: moved)))
           from written in unless(applied.Moved.IsEmpty,
               from opened in when(_gesture.Value.IsNone,
                   from prior in IO.lift(() => inputs.Map(static port => (port.Parameter, Data: port.Parameter.PersistentDataWeak)).Strict())
                   from withdrawn in DocumentEdits.Recorded(
                       owner, new Record(new VerbNoun("Edit", owner.Nomen.Name), [.. prior.Map(static row => (Grasshopper2.Undo.Action)new PersistentDataAction(row.Parameter, Guid.Empty))]))
                   from begun in _gesture.Exchange(_ => Some(new Gesture(cell, applied.Before, prior, withdrawn)))
                   select unit).As()
               from stored in IO.lift(() => {
                   Stored(applied.Moved);
                   Optional(owner.Document).Iter(document => applied.Moved.Iter(port => document.Solution.DelayedExpire(port.Parameter)));
               })
               select unit).As()
           from closed in when(applies, _gesture.Exchange(static _ => None).Map(static _ => unit)).As()
           select unit;

    private Unit Stored(Seq<WidgetInput<TState>> moved)
        => _shown.Value.Map(static slot => slot.Value.Cell.Value.State) switch {
            var states => moved.Iter(port => port.Write(states)),
        };

    private IO<Unit> Restored
        => _gesture.Exchange(static _ => None).Bind(open => open.Traverse(begun =>
            IO.lift(() => {
                begun.Prior.Iter(static row => row.Parameter.PersistentDataWeak = row.Data);
                atomic(() => begun.Cell.Swap(row => row with { State = begun.Pressed }));
                Optional(owner.Document).Iter(document => begun.Prior.Iter(row => document.Solution.DelayedExpire(row.Parameter)));
            }) >> begun.Withdrawn).As().Map(static _ => unit));

    // --- [LIFECYCLE]

    public IO<Unit> Attached
        => from open in IO.env
           from document in IO.lift(Conversions.Required(owner.Document, subject: owner.Nomen.Name))
           from kept in Products.Changed(() => _scope.Value, value => atomic(() => _scope.Value = value), Some(open))
           from cleared in Products.Released(_shown.Exchange(static _ => HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>()).Map(_ => _declared.Clear()))
           from dressed in Subscriptions.Merged(
                   Subscriptions.Inline<ObjectEventArgs>(h => owner.SelectedChanged += h, h => owner.SelectedChanged -= h).Signal,
                   Subscriptions.Inline<ObjectEventArgs>(h => owner.ActivityChanged += h, h => owner.ActivityChanged -= h).Signal,
                   Subscriptions.Inline<ObjectEventArgs>(h => owner.DisplayChanged += h, h => owner.DisplayChanged -= h).Signal,
                   Subscriptions.Inline<DocumentStateEventArgs>(h => document.StateChanged += h, h => document.StateChanged -= h).Signal,
                   Subscriptions.Inline<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static handler => handler.Invoke)
                       .DistinctUntilChanged(
                           static _ => unit,
                           _ => (document.Display.Enabled, document.Display.OnlySelected, document.Display.DrawWires, document.Display.DrawMeshes, document.Display.Guises, Defaults.UserDefault))
                       .Signal)
               .Attach(_ => Dressed)
           select unit;

    private IO<Unit> Dressed
        => from present in Presented
           from slots in IO.lift(() => toSeq(_shown.Value.Values))
           from presented in slots.TraverseM(slot =>
               from row in IO.lift(() => slot.Value.Cell.Value)
               let next = present(row)
               from swapped in Swapped(slot.Value.Cell, current => current == row && current.Presence != next.Presence ? Some(next) : None)
               select unit).As()
           select unit;
}
