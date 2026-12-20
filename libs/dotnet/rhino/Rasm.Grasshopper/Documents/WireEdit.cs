using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

public closed record WireEdit {
    public sealed record Between(WireEnds Endpoints, Func<IParameter, IParameter, WireEdit> Edit) : WireEdit;

    public sealed record Connect(IParameter Source, IParameter Target, int AtSource = int.MaxValue, int AtTarget = int.MaxValue) : WireEdit;

    public sealed record Disconnect(IParameter Source, IParameter Target) : WireEdit;

    public sealed record Insert(IParameter Parameter, Side Side, IParameter Inserted) : WireEdit;

    public sealed record Split(IParameter Source, IParameter Target, IParameter Inserted) : WireEdit {
        public PointF? At { get; init; }
    }

    public sealed record Splice(IParameter Middle) : WireEdit;

    public sealed record Retype(IParameter Relay) : WireEdit {
        public StateAspects Aspects { get; init; } = StateAspects.Revertable;
    }

    public sealed record Rename(IParameter Start, Side Side, string Name) : WireEdit;

    internal Fin<Unit> Apply(Document document, ActionList actions) {
        Seq<IParameter> Ends(Connections links) => Conversions.Rows(links.Forwards.Select(document.Objects.FindParameter));

        Fin<Unit> Floating(IParameter parameter)
            => DocumentEdit.Member(document, parameter).Bind(_ => Fault.Unless(parameter.Kind is Kind.Floating, RhinoReason.Invalid, (parameter.InstanceId, parameter.Kind)));

        Fin<Unit> Delete(IParameter parameter) => Fault.Unless(document.Methods.DeleteObjects([parameter], wires: null, actions) is 1, RhinoReason.Declined, parameter.InstanceId);

        Fin<WireData> Existing(IParameter source, IParameter target)
            => from left in DocumentEdit.Member(document, source)
               from right in DocumentEdit.Member(document, target)
               from found in WireData.TryCreate(source, target, out WireData wire) ? Fin.Succ(wire)
                   : Fault.Of(RhinoReason.Missing, (source.InstanceId, target.InstanceId))
               select found;

        Fin<Unit> Link(IParameter source, IParameter target, int atSource, int atTarget) {
            int Position(int requested, int current, int count)
                => (requested, current) switch {
                    (int.MaxValue, >= 0) => current,
                    (_, >= 0) => int.Clamp(requested, 0, count - 1),
                    _ => int.Clamp(requested, 0, count),
                };

            int output = source.Outputs.IndexOf(target.InstanceId);
            int input = target.Inputs.IndexOf(source.InstanceId);
            int left = Position(atSource, output, source.Outputs.Count);
            int right = Position(atTarget, input, target.Inputs.Count);
            bool connected = output >= 0;
            return (connected, input >= 0) switch {
                (true, true) when output == left && input == right => unit,
                (true, false) or (false, true) => Fault.Of(RhinoReason.Invalid, (source.InstanceId, target.InstanceId, output, input)),
                _ => Fault.Unless((!connected || Connections.Disconnect(source, target, actions))
                    && Connections.Connect(source, target, left, right, actions), RhinoReason.Declined, (source.InstanceId, target.InstanceId)),
            };
        }

        return this switch {
            Between held =>
                from source in Conversions.Required(document.Objects.FindParameter(held.Endpoints.Source), subject: held.Endpoints.Source)
                from target in Conversions.Required(document.Objects.FindParameter(held.Endpoints.Target), subject: held.Endpoints.Target)
                from edited in held.Edit(source, target).Apply(document, actions)
                select edited,
            Connect connect =>
                from source in DocumentEdit.Member(document, connect.Source)
                from target in DocumentEdit.Member(document, connect.Target)
                from distinct in Fault.Unless(connect.Source != connect.Target, RhinoReason.Invalid, connect.Source.InstanceId)
                from linked in Link(connect.Source, connect.Target, connect.AtSource, connect.AtTarget)
                select unit,
            Disconnect cut =>
                from wire in Existing(cut.Source, cut.Target)
                from removed in Fault.Unless(wire.TryDisconnect(document, actions), RhinoReason.Declined, wire)
                select unit,
            Insert insert =>
                from side in Conversions.Known(insert.Side)
                from located in DocumentEdit.Member(document, insert.Parameter)
                from ends in Conversions.Required(insert.Parameter.Attributes as IParameterAttributes, subject: insert.Parameter.Nomen.Name)
                from free in Unwired(insert.Inserted)
                from placed in InsertBetween(document, insert with { Side = side }, ends, actions)
                select unit,
            Split split =>
                from wire in Existing(split.Source, split.Target)
                from free in Unwired(split.Inserted)
                from position in split.At is { } point ? Fin.Succ(point) : Midpoint(split.Source, split.Target)
                from placed in DocumentEdit.PlaceObject(document, split.Inserted, position, actions)
                from removed in Fault.Unless(wire.TryDisconnect(document, actions), RhinoReason.Declined, wire)
                from first in Link(split.Source, split.Inserted, wire.SourceIndex, 0)
                from second in Link(split.Inserted, split.Target, 0, wire.TargetIndex)
                select unit,
            Splice { Middle: var middle } =>
                from located in Floating(middle)
                from sources in Ends(middle.Inputs).Traverse(source => Existing(source, middle).Map(_ => source)).As()
                from targets in Ends(middle.Outputs).Traverse(target => Existing(middle, target).Map(_ => target)).As()
                let sourceIds = toHashSet(sources.Map(static source => source.InstanceId))
                from paired in Fault.Unless(sources.Count > 0 && sources.Count == middle.Inputs.Count && targets.Count > 0
                    && targets.Count == middle.Outputs.Count && !targets.Exists(target => sourceIds.Contains(target.InstanceId)),
                    RhinoReason.Invalid, middle.InstanceId)
                from wired in (sources.Count, targets.Count) switch {
                    (1, 1) when sources[0].Outputs.IndexOf(targets[0].InstanceId) < 0 =>
                        Fault.Unless(Connections.CutOutMiddleMan(sources[0], middle, targets[0], actions), RhinoReason.Declined, middle.InstanceId),
                    _ => (from right in targets from left in sources select (Left: left, Right: right))
                        .FoldM(unit, (_, pair) => Link(pair.Left, pair.Right,
                            pair.Left.Outputs.IndexOf(pair.Right.InstanceId) >= 0 ? int.MaxValue : pair.Left.Outputs.IndexOf(middle.InstanceId),
                            pair.Right.Inputs.IndexOf(pair.Left.InstanceId) >= 0 ? int.MaxValue : pair.Right.Inputs.IndexOf(middle.InstanceId))).As(),
                }
                from deleted in Delete(middle)
                select unit,
            Retype { Relay: var relay, Aspects: var aspects } =>
                from located in Floating(relay)
                let sources = Ends(relay.Inputs)
                from typed in Conversions.Required(ObjectProxies.CreateOverlappingParameter(sources.IsEmpty ? Ends(relay.Outputs) : sources), subject: relay.InstanceId)
                from copied in Try.lift(() => {
                    typed.UserName = relay.UserName;
                    AbstractParameter.SiphonProperties(relay, typed, aspects);
                    return unit;
                }).Run()
                from placed in DocumentEdit.PlaceObject(document, typed, relay.Attributes.Bounds.Center, actions)
                from migrated in Transfer(document, relay, typed, Side.Input, actions)
                from forwarded in Transfer(document, relay, typed, Side.Output, actions)
                from deleted in Delete(relay)
                select unit,
            Rename rename =>
                from side in Conversions.Known(rename.Side)
                from located in DocumentEdit.Member(document, rename.Start)
                let chain = rename.Start.Cons(Reachability.From(Seq(rename.Start), members => members
                    .Filter(member => member == rename.Start || member.Kind is Kind.Floating)
                    .Bind(member => Ends(side switch {
                        Side.Input => member.Inputs,
                        Side.Output => member.Outputs,
                    })))).Strict()
                select chain.Filter(member => member.UserName != rename.Name).Iter(member => {
                    actions.Add(new RenameAction(member));
                    member.UserName = rename.Name;
                }),
        };
    }

    private static Fin<Unit> Unwired(IParameter parameter)
        => Fault.Unless(parameter.Document is null && parameter.ParentObject is null && parameter.Kind is Kind.Floating
            && parameter.Inputs.Count == 0 && parameter.Outputs.Count == 0, RhinoReason.Invalid, parameter.InstanceId);

    private static Fin<PointF> Midpoint(IParameter source, IParameter target)
        => (source.Attributes, target.Attributes) switch {
            (IParameterAttributes { Outlet: var outlet }, IParameterAttributes { Inlet: var inlet })
                => new PointF(float.Lerp(outlet.X, inlet.X, 0.5f), float.Lerp(outlet.Y, inlet.Y, 0.5f)),
            _ => Fault.Of(RhinoReason.Missing, (source.InstanceId, target.InstanceId)),
        };

    private static Fin<Unit> InsertBetween(Document document, Insert insert, IParameterAttributes ends, ActionList actions) {
        IParameter added = insert.Inserted;
        added.Attributes.Layout(Shape.Default);
        SizeF offset = new(SnappingSettings.Current.HorizontalGapSize + added.Attributes.Bounds.Width / 2f, 0f);
        (PointF point, IParameter source, IParameter target) = insert.Side switch {
            Side.Input => (ends.Inlet - offset, added, insert.Parameter),
            Side.Output => (ends.Outlet + offset, insert.Parameter, added),
        };
        return from placed in DocumentEdit.PlaceObject(document, added, point, actions)
               from moved in Transfer(document, insert.Parameter, added, insert.Side, actions)
               from linked in Fault.Unless(Connections.Connect(source, target, actions), RhinoReason.Declined, (source.InstanceId, target.InstanceId))
               select unit;
    }

    private static Fin<Unit> Transfer(Document document, IParameter original, IParameter replacement, Side side, ActionList actions)
        => toSeq((side is Side.Input ? original.Inputs : original.Outputs).Forwards).Strict()
            .Traverse(id => Conversions.Required(document.Objects.FindParameter(id), subject: id).Bind(other => {
                (IParameter source, IParameter target) = side is Side.Input ? (other, original) : (original, other);
                return WireData.TryCreate(source, target, out _) ? Fin.Succ(other)
                    : Fault.Of(RhinoReason.Missing, (source.InstanceId, target.InstanceId));
            })).As().Bind(peers => peers.FoldM(unit, (_, peer) => Fault.Unless(side is Side.Input
                ? Connections.ReplaceTarget(peer, original, replacement, actions)
                : Connections.ReplaceSource(original, replacement, peer, actions), RhinoReason.Declined, (original.InstanceId, peer.InstanceId))).As());
}

public closed record SideEdit {
    public sealed record Add(IParameter Parameter, Side Side, int At) : SideEdit;

    public sealed record Remove(IParameter Parameter) : SideEdit;

    public sealed record Order(Side Side, Func<IParameter, double> Rank) : SideEdit;

    public sealed record Show(IParameter Parameter, bool Shown) : SideEdit;

    public sealed record Create(Side Side, int At) : SideEdit;

    internal Fin<Unit> Apply(Component component, ActionList actions) {
        ComponentParameters parameters = component.Parameters;
        return this switch {
            Add add when component.Document?.Objects.Contains(add.Parameter.InstanceId, ObjectLevel.Both) is true
                => Fault.Of(RhinoReason.Repeated, add.Parameter.InstanceId),
            Add add => Conversions.Known(add.Side).Map(side => {
                Action<IParameter, int, ActionList> insert = side is Side.Input ? parameters.AddInput : parameters.AddOutput;
                insert(add.Parameter, add.At, actions);
                return unit;
            }),
            Remove { Parameter: var parameter } => (parameters.IndexOfInput(parameter), parameters.IndexOfOutput(parameter)) switch {
                ( >= 0 and var index, _) => RemoveAt(Side.Input, index),
                (_, >= 0 and var index) => RemoveAt(Side.Output, index),
                _ => Fault.Of(RhinoReason.OutOfRange, (component.InstanceId, parameter.InstanceId)),
            },
            Order order => Sort(order),
            Show show when component is ModularComponent modular => Seq(modular.ModularInputs, modular.ModularOutputs)
                .Choose(list => Conversions.Present(list.IndexOf(show.Parameter)).Map(index => (List: list, Index: index)))
                .Head.ToFin(Fault.Of(RhinoReason.OutOfRange, (component.InstanceId, show.Parameter.InstanceId)))
                .Bind(found => {
                    Action<int, ActionList> change = show.Shown ? found.List.Show : found.List.Hide;
                    change(found.Index, actions);
                    return Fault.Unless(found.List.IsVisible(found.Index) == show.Shown, RhinoReason.Declined, (component.InstanceId, show.Parameter.InstanceId, show.Shown));
                }),
            Show => Fault.Of(RhinoReason.Mismatched, component.Nomen.Name),
            Create create => Conversions.Known(create.Side).Bind(side => Edit(side, create.At, component.CanCreateParameter, component.DoCreateParameter)),
        };

        Fin<Unit> Edit(Side side, int index, Func<Side, int, bool> allowed, Action<Side, int, ActionList> perform)
            => Fault.Unless(allowed(side, index), RhinoReason.Declined, (component.InstanceId, side, index)).Map(_ => {
                perform(side, index, actions);
                return unit;
            });

        Fin<Unit> RemoveAt(Side side, int index) {
            Action<int, ActionList> remove = side is Side.Input ? parameters.RemoveInput : parameters.RemoveOutput;
            return component.SupportsVariableParameters
                ? Edit(side, index, component.CanRemoveParameter, component.DoRemoveParameter)
                : Try.lift(() => remove(index, actions)).Run();
        }

        Fin<Unit> Sort(Order order)
            => Conversions.Known(order.Side).Bind(side => {
                double[] ranks = [.. (side is Side.Input ? parameters.Inputs : parameters.Outputs).Select(order.Rank)];
                return Fault.Unless(ranks.All(double.IsFinite), RhinoReason.Invalid, side).Map(_ => {
                    actions.Add(new ParameterOrderAction(component, side));
                    Action<double[]> sort = side is Side.Input ? parameters.SortInputs : parameters.SortOutputs;
                    sort(ranks);
                    return unit;
                });
            });
    }
}
