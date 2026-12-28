using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Solved<TInput, TOutput>(TInput Input, Option<TOutput> Output) where TInput : notnull where TOutput : notnull {
    public Progress Progress { get; init; } = new Progress.Done();
    public Seq<Message> Notices { get; init; }
}

internal interface IStateHost {
    public Fin<StateSource<TState>> State<TState>() where TState : notnull;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ObjectState {
    private sealed record Field(Grasshopper2.Components.Side Side, StateShape Shape, Seq<StateMember> Members, Option<Port> Port, Seq<Field> Children) {
        internal Key Path { get; } = Members.Fold(s_input, static (outer, member) => member.Key.Under(outer));
        internal bool Compact { get; } = Shape is StateShape.Sequence { Element: not StateShape.Maybe } && Slot.Element(Shape.Type).IsNone;
        internal Func<object?, Fin<object?>>? Read { get; } = Port.IsSome ? Inlet.Plain(Shape.Type, new Slot()).Project : null;
        internal Func<object?, Fin<object?>>? Write { get; } = Port.IsSome && Side is Grasshopper2.Components.Side.Input ? Outlet.Projection(Shape) : null;
        internal Seq<Field> Leaves => Children.IsEmpty ? [this] : Children.Bind(static child => child.Leaves).Strict();

        internal static Field Of(StateShape shape, Seq<Port> ports, Grasshopper2.Components.Side side, Seq<StateMember> members = default) {
            Seq<string> chain = members.Map(static member => member.Key.Identifier).Strict();
            Option<Port> match = members switch {
                [] when ports is [var only] && (only.ValueType == shape.Type || shape is StateShape.Sequence or StateShape.Maybe || Slot.Element(shape.Type).IsSome) => Some(only),
                [] => None,
                [var first, ..] => ports.Find(port => port.Reaches(first.Owner, chain))
                    || ports.Find(port => members.Count is 1 && port.Key.Cons(port.Origin.Cons(port.Formerly))
                        .Exists(key => string.Equals(key.Label, first.Key.Identifier, StringComparison.OrdinalIgnoreCase))),
            };
            bool expand = match.IsNone && (members.IsEmpty || members.Last.Exists(last => ports.Exists(port => port.MemberPaths.Exists(path =>
                path.Count > members.Count && path.Take(path.Count - 1).Exists(step => step.Owner == last.Owner && string.Equals(step.Member, last.Key.Identifier, StringComparison.Ordinal))))));
            return new(side, shape, members, match, expand
                ? toSeq((shape.Parameters + shape.Stored).DistinctBy(static member => member.Key))
                    .Map(member => Of(member.Shape, ports, side, members.Add(member))).Strict() : []);
        }

        internal Option<object> Held(object owner) => Members.Fold(Some(owner), static (held, member) => held.Bind(member.Held));

        internal Fin<T> Value<T>(HashMap<Key, Bound> bindings) where T : notnull
            => Decoded(bindings).Bind(value => value.ToFin(Fault.Of(RhinoReason.Missing, Shape.Type))).Bind(value => Conversions.Cast<T>(value));

        private Fin<Option<object>> Decoded(HashMap<Key, Bound> bindings)
            => Children.IsEmpty && (Port.IsSome || !Members.IsEmpty)
                ? bindings.Find(Path).Traverse(static bound => bound.Value).As().Map(static value => value.Flatten())
                : Children.Traverse(child => child.Decoded(bindings).Map(value => (child.Members[^1].Key, value))).As()
                    .Bind(values => Shape.Read(new Constructing(Shape, toHashMap(values))));
    }

    private sealed class Constructing(StateShape shape, HashMap<Key, Option<object>> values) : IShapeReader<Fin<Option<object>>> {
        public Fin<Option<object>> Read<T>() where T : notnull => shape.Built<T>(member => values.Find(member.Key).Flatten()).Map(static value => Some<object>(value));
    }

    private sealed record Bound(Component Owner, Field Field, Port Port, Seq<Target> Targets) {
        internal bool Locked => Port.Placement is Placement.Pinned || (Port.Placement is not Placement.Panel
            && (!Port.Wire.CanInitialize || Targets.Exists(static target => target.Locked)));

        internal Fin<Option<object>> Value
            => (Port.Placement switch {
                Placement.Panel or Placement.Pinned => Port.Setting(Owner),
                Placement.Repeated => Port.Wire.Unpacked(Garden.ITwigFromPears(Targets.Select(static target => target.Data as IPear))),
                Placement.Wired or Placement.Optional or Placement.Viewport => Port.Wire.Unpacked(Targets[0].Data),
            }).Bind(value => value is null && Field.Side is Grasshopper2.Components.Side.Input && Port.HasDefault ? Port.Setting(Owner) : Fin.Succ(value))
            .Bind(Fin<Option<object>> (value) => (value, Field.Read) switch {
                (null, _) when Field.Shape is not StateShape.Maybe => Fin.Succ<Option<object>>(None),
                (_, { } read) => read(value).Map(static held => Optional(held)),
                (IPear pear, _) => Some(pear.Item),
                _ => Optional(value),
            });

        internal Fin<Seq<DocumentEdit>> Assign(Option<object> value)
            => from writable in Fault.Unless(!Locked, RhinoReason.Declined, Port.Key)
               from held in Field.Write is { } write && value.IsSome ? write(value.ValueUnsafe()) : Fin.Succ(value.ValueUnsafe())
               from edits in Port.Placement is Placement.Panel ? Port.Stored(Owner, held).Map(static edit => Seq(edit)) : Assigned(held)
               select edits;

        private Fin<Seq<DocumentEdit>> Assigned(object? held)
            => from data in Port.Wire.Packed(Port.Access, held)
               let targets = Field.Compact && Port.Placement is Placement.Repeated && Targets.Count != data.LeafCount
                   ? Targets.Filter(static target => target.Data is not null).Strict() : Targets
               from matched in Fault.Unless(Port.Placement is not Placement.Repeated || targets.Count == data.LeafCount,
                   RhinoReason.Mismatched, (Port.Key, targets.Count, data.LeafCount))
               select targets.Map((target, index) => target.Assign(data, index, held is not (IPear or ITwig or ITree), Field.Compact)).Strict();
    }

    private sealed record Target(IParameter Parameter, ITree Tree, Access Mode, Site Site) {
        internal static Target Of(IParameter parameter, Grasshopper2.Components.Side side, Access mode, Option<Site> focus) {
            ITree tree = (side is Grasshopper2.Components.Side.Output || parameter.IsDriven() ? parameter.State?.Data?.Tree() : null)
                ?? (side is Grasshopper2.Components.Side.Input ? parameter.PersistentDataWeak : null) ?? Garden.ITreeEmpty();
            return new(parameter, tree, mode, focus.IfNone(() => tree.FirstSite(mode)));
        }

        internal object? Data => Mode switch {
            Access.Item => Tree.IsCoincidentWith(Site) ? Tree.Pears[Site] : null,
            Access.Twig => Tree.Paths.Exists(Site.Path) ? Tree.Twigs[Site.Path] : Garden.ITwigEmpty(),
            Access.Tree => Tree,
        };

        internal bool Locked => Parameter.IsDriven() || Data switch {
            IPear pear => pear.Meta.HasReferenceId(),
            ITwig twig => twig.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            ITree tree => tree.NonNullPears.Any(static pear => pear.Meta.HasReferenceId()),
            _ => Site.Item is not 0 && !Tree.IsCoincidentWith(Site),
        };

        internal DocumentEdit Assign(ITree data, int index, bool preserve, bool compact)
            => DocumentEdit.SetData(Parameter, Tree.WithData(Site, Mode, data, preserve, compact, index), Some(Tree));
    }

    private static readonly Key s_input = new Key.Named(nameof(Solved<,>.Input));
    private static readonly Seq<Key> s_results = [
        new Key.Named(nameof(Solved<,>.Output)), new Key.Named(nameof(Solved<,>.Progress)), new Key.Named(nameof(Solved<,>.Notices)),
    ];

    // --- [SOURCES]

    internal static Fin<StateSource<TState>> Of<TState>(IDocumentObject owner, Func<Port, Option<Site>>? focus = null) where TState : notnull
        => (owner, typeof(TState)) switch {
            (IDeclaredHost host, { IsConstructedGenericType: true } type) when type.GetGenericTypeDefinition() == typeof(Solved<,>)
                => Conversions.Cast<StateSource<TState>>(StateShape.Of(type.GenericTypeArguments[0]).Read(new Inputs(host.Host, type.GenericTypeArguments[1], focus)), owner.InstanceId),
            (IStateHost host, _) => host.State<TState>(),
            (IParameter<TState> parameter, _) => Persisted(parameter),
            _ => Fault.Of(RhinoReason.Mismatched, (owner.Nomen.Name, typeof(TState))),
        };

    private sealed record Inputs(ComponentHost Host, Type Output, Func<Port, Option<Site>>? Focus) : IShapeReader<object> {
        public object Read<TInput>() where TInput : notnull => StateShape.Of(Output).Read(new Outputs<TInput>(Host, Focus));
    }

    private sealed record Outputs<TInput>(ComponentHost Host, Func<Port, Option<Site>>? Focus) : IShapeReader<object> where TInput : notnull {
        public object Read<TOutput>() where TOutput : notnull => Solving<TInput, TOutput>(Host, Focus);
    }

    private static StateSource<T> Persisted<T>(IParameter<T> parameter) where T : notnull
        => StateSource.Of(
            IO.lift(() => toSeq(parameter.PersistentData.NonNullItems).Strict()).OnMainThread,
            Changes(parameter),
            commit => (from document in IO.lift(() => Conversions.Required(parameter.Document, subject: parameter.InstanceId))
                       from environment in IO.env
                       from edited in document.Edit((commit.Name, parameter.Nomen.Name), DocumentEdit.SetData(parameter, before =>
                           before.NonNullPears.Any(static pear => pear.Meta.HasReferenceId())
                               ? Fault.Of(RhinoReason.Unwritable, parameter.InstanceId) : before.MapItems(commit.Change, environment.Token)))
                       select unit).OnMainThread) with { Atomic = true };

    private static StateSource<Solved<TInput, TOutput>> Solving<TInput, TOutput>(ComponentHost host, Func<Port, Option<Site>>? focus)
        where TInput : notnull where TOutput : notnull {
        Component owner = host.Owner;
        Field input = Field.Of(StateShape.Of<TInput>(), host.Ports.Inputs, Grasshopper2.Components.Side.Input);
        Field output = Field.Of(StateShape.Of<TOutput>(), host.Ports.Outputs, Grasshopper2.Components.Side.Output);
        Seq<Field> members = input.Leaves;
        Seq<Field> outputs = output.Leaves;
        Atom<(Option<TInput> Input, Option<TOutput> Output)> kept = Atom((Option<TInput>.None, Option<TOutput>.None));
        IO<ParameterLayout> layout = IO.lift(() => new ParameterLayout(owner, host.Ports));
        HashMap<Key, Bound> Bindings(ParameterLayout ports, Seq<Field> fields)
            => toHashMap(fields.Choose(field => field.Port.Bind(port => {
                Option<Site> site = focus?.Invoke(port) ?? Option<Site>.None;
                Seq<Target> attached = ports.Attached(port, field.Side)
                    .Map(parameter => Target.Of(parameter, field.Side, port.Placement is Placement.Repeated ? Access.Item : port.Access, site)).Strict();
                return Conversions.Present(!attached.IsEmpty || port.Placement is Placement.Repeated or Placement.Panel or Placement.Pinned,
                    (field.Path, new Bound(owner, field, port, attached)));
            })));

        IO<(Solved<TInput, TOutput> Shown, HashMap<Key, Bound> Inputs)> read =
            from ports in layout
            let inputs = Bindings(ports, members)
            let state = owner.State
            let progress = state.Phase switch {
                Grasshopper2.Doc.Phase.Completed => (Progress)new Progress.Done(),
                Grasshopper2.Doc.Phase.Computing => new Progress.Running(None),
                Grasshopper2.Doc.Phase.Expired or Grasshopper2.Doc.Phase.Irrelevant => new Progress.Waiting(),
                Grasshopper2.Doc.Phase.Cancelled => new Progress.Failed(Errors.Cancelled),
                Grasshopper2.Doc.Phase.Faulted => new Progress.Failed(Error.New(state.FaultException)),
            }
            let current = input.Value<TInput>(inputs)
            let result = output.Value<TOutput>(Bindings(ports, outputs))
            from held in kept.SwapIO(prior => (current.ToOption() || prior.Input, progress is Progress.Done ? result.ToOption() : prior.Output || result.ToOption()))
            let notices = toSeq(owner.IterateOverAllMessages()).Strict()
            let errors = notices.Filter(static message => message.Level is MessageLevel.Error)
                .Map(static Error (message) => Fault.Of(RhinoReason.Unfinished, message.Text,
                    inner: Conversions.Present(message.Info).Map(static info => Error.New(info))))
                .Strict()
            let status = current.Match(
                Succ: _ => progress switch {
                    Progress.Done when !errors.IsEmpty => new Progress.Failed(Error.Many(errors)),
                    Progress.Done => result.Match(Succ: _ => progress, Fail: static error => new Progress.Failed(error)),
                    Progress.Waiting or Progress.Running or Progress.Failed => progress,
                },
                Fail: static error => new Progress.Failed(error))
            from shown in IO.lift(held.Input.Match(Some: static value => value, None: () => current))
            select (Shown: new Solved<TInput, TOutput>(shown, held.Output) { Progress = status, Notices = notices }, Inputs: inputs);

        return StateSource.Of(
            read.Map(static current => current.Shown).OnMainThread,
            Changes(owner),
            commit => (from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.InstanceId))
                       from edited in document.Edit((commit.Name, owner.Nomen.Name),
                       from current in read
                       from next in IO.lift(commit.Change(current.Shown))
                       from edits in IO.lift(Assigned(members, current.Inputs, current.Shown.Input, next.Input))
                       select edits)
                       select unit).OnMainThread) with {
            Atomic = true,
            Locked = layout.Map(ports => Bindings(ports, members)).Map(inputs => toHashSet(s_results + members.Filter(member => inputs.Find(member.Path).ForAll(static bound => bound.Locked))
                .Map(static member => member.Path))).OnMainThread,
        };
    }

    private static Fin<Seq<DocumentEdit>> Assigned(Seq<Field> members, HashMap<Key, Bound> bindings, object held, object next)
        => members.Choose(member => {
            Option<object> value = member.Held(next);
            return value == member.Held(held) ? None : Some((Key: member.Path, Value: value));
        }).Traverse(change => bindings.Find(change.Key).ToFin(Fault.Of(RhinoReason.Missing, change.Key)).Bind(bound => bound.Assign(change.Value))).As()
            .Map(static edits => edits.Flatten().Strict());

    private static Source<Unit> Changes(IDocumentObject owner)
        => Optional(owner.Document)
            .Map(static document => DocumentSolutions.Started(document).Signal() + DocumentSolutions.Stopped(document).Signal())
            .Fold(
                HostEvent.Of<ObjectEventArgs>(handler => owner.Expired += handler, handler => owner.Expired -= handler).Signal()
                    + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler).Signal(),
                static (signals, stopped) => signals + stopped)
            .PerTurn().Signal().Feed;
}
