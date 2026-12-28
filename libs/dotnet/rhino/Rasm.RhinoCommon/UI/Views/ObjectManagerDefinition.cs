using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.ObjectManager;
using Rhino.Render;
using Rhino.UI.Controls;
using UUIDNext;

namespace Rasm.RhinoCommon.UI.Views;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NodeKey(Guid Type, string Id) {
    internal static NodeKey Of(ObjectManagerNode node) => new(node.TypeId, node.Id);
}

public sealed record NodeDrop(ObjectManagerNodeDropTarget.ObjectManagerNodeDropTargets Target, Guid Id, uint Document);

[Description("Value of a node in Rhino's Object Manager, whose name a script reads and sets it by")]
public sealed record NodeParameter {
    private NodeParameter(Guid id, CommandPresentation presentation, IO<object> read, Option<Func<object, IO<Unit>>> write)
        => (Id, Presentation, Name, Read, Write) = (id, presentation, presentation.Name, read, write);

    public Guid Id { get; }
    public CommandPresentation Presentation { get; init; }
    public string Name { get; init; }
    internal IO<object> Read { get; }
    internal Option<Func<object, IO<Unit>>> Write { get; }

    public static NodeParameter Of<T>(Guid id, CommandPresentation presentation, IO<T> read, Func<T, IO<Unit>>? write = null) where T : notnull
        => new(id, presentation, read.Map<object>(static value => value),
            Optional(write).Map<Func<object, IO<Unit>>>(apply => value => IO.lift(() => Conversions.Cast<T>(value, id)).Bind(apply)));

    [Description("A property of a state as a panel, a prompt and a menu show it, within the limits it has there")]
    public static NodeParameter Of<TState, T>(StateSource<TState> source, Property<TState, T> property) where TState : notnull where T : notnull
        => Of(Uuid.NewNameBased(typeof(TState).GUID, property.Key.Identifier), new CommandPresentation(property.Key.Identifier) { Caption = property.Name, Help = property.Help },
            source.Read.Bind(targets => IO.lift(targets.Head.Bind(property.Read).ToFin(Fault.Of(RhinoReason.Missing, property.Key)))),
            property.Settable ? value => source.Write(new Commit<TState>(property.Name, state => property.Written(state, value))) : null);
}

public sealed record NodeDefinition(NodeKey Key, CommandPresentation Presentation) {
    public Option<Func<Size, IO<Bitmap>>> Preview { get; init; }
    public Seq<NodeParameter> Parameters { get; init; }
    public Option<CommandItem<Func<Seq<NodeKey>, IO<Unit>>>> Default { get; init; }
    public Seq<Seq<CommandItem<Func<Seq<NodeKey>, IO<Unit>>>>> Commands { get; init; }
    public IO<bool> Selected { get; init; } = IO.pure(value: false);
    public Option<Func<NodeDrop, Option<IO<Unit>>>> Drop { get; init; }
    public Seq<HostView.Section> Sections { get; init; }
    public Option<Func<DisplayPipeline, uint, DisplayPen, IO<Unit>>> Highlight { get; init; }
    public bool SupportsMultipleSelection { get; init; } = true;

    internal Seq<MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>> Entries
        => MenuEntry.Projected(
            Uuid.NewNameBased(Key.Type, Key.Id),
            Default.ToSeq().Map(static item => Seq(item)) + Commands);
}

public sealed record ObjectManagerDefinition(CommandPresentation Presentation, Func<Option<NodeKey>, IO<Seq<NodeDefinition>>> Children) {
    public Func<NodeKey, IO<Option<NodeDefinition>>> Find { get; init; } = static _ => IO.pure(Option<NodeDefinition>.None);

    internal IO<Unit> Registered
        => IO.lift(static () => Session.Product).Bind(product =>
            Scopes.Acquired(Scopes.Transfer(() => new HostedExtension(this, product), extension => IO.lift(() => ObjectManager.RegisterExtension(extension)).Map(_ => extension)),
                static extension => IO.lift(() => ObjectManager.UnregisterExtension(extension.Id)).Ensuring(IO.lift(extension.Dispose)).OnMainThread))
            .Map(unit).Scoped().OnMainThread;
}

file sealed class Registrations<TKey, T> where TKey : notnull where T : class, IDisposable {
    private readonly Lock _gate = new();
    private Dictionary<TKey, T>? _items = [];

    internal bool Closed => Volatile.Read(ref _items) is null;

    internal bool Contains(TKey key) {
        lock (_gate) return _items?.ContainsKey(key) is true;
    }

    internal Option<T> Open(TKey key, Func<T> make, Action<T> update) {
        lock (_gate) return Optional(_items).Map(items => Optional(items.GetValueOrDefault(key)).Match(
            Some: held => { update(held); return held; },
            None: () => items[key] = make()));
    }

    internal IO<Unit> Close => IO.lift(() => {
        lock (_gate) return Interlocked.Exchange(ref _items, value: null);
    }).Bind(static items => items is null ? unitIO : Calls.Each(toSeq(items.Values).Map(static item => IO.lift(item.Dispose))).Map(unit));
}

file sealed class HostedExtension(ObjectManagerDefinition definition, Guid plugIn) : ObjectManagerExtension {
    private readonly Registrations<NodeKey, HostedNode> _nodes = new();

    // --- [IDENTITY]

    public override Guid PlugInId => plugIn;

    public override Guid Id => Uuid.NewNameBased(plugIn, definition.Presentation.Name);

    public override string EnglishName => definition.Presentation.Caption;

    public override string LocalizedName => definition.Presentation.Text;

    // --- [NODES]

    public override ObjectManagerNode[] ChildNodes(ObjectManagerNode node)
        => Optional(node).Map(NodeKey.Of) switch {
            var parent when parent.Exists(_nodes.Contains) => [],
            var parent => Listed(parent, None),
        };

    public override ObjectManagerNode? CreateNodeFromArchive(Guid type, BinaryArchiveWriter archive)
        => _nodes.Closed ? null : Session.Run(
            from reader in IO.lift(() => new BinaryArchiveReader(archive.NonConstPointer()))
            from id in IO.lift(reader.ReadString)
            from read in IO.lift(() => Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, type))
            from found in definition.Find(new NodeKey(type, id))
            select found.Bind(node => Hosted(node, None, restoring: true))).ToOption().Flatten().ValueUnsafe();

    internal ObjectManagerNode[] Listed(Option<NodeKey> parent, Option<HostedNode> owner)
        => _nodes.Closed ? [] : [.. Session.Run(definition.Children(parent)).IfFail([]).Choose(child => Hosted(child, owner))];

    private Option<HostedNode> Hosted(NodeDefinition node, Option<HostedNode> owner, bool restoring = false)
        => _nodes.Open(node.Key, () => new HostedNode(this, node, owner), live => live.Update(node, owner, restoring));

    // --- [CLEANUP]

    protected override void Dispose(bool disposing)
        => ignore(when(disposing, _nodes.Close).As().Ensuring(IO.lift(() => base.Dispose(disposing))).RunSafe().IfFail(static error => Session.Failed(error)));
}

file sealed class HostedNode(HostedExtension extension, NodeDefinition definition, Option<HostedNode> owner) : ObjectManagerNode {
    private readonly Atom<(NodeDefinition Definition, Option<HostedNode> Owner)> _held = Atom((definition, owner));
    private readonly Registrations<(Guid Id, Seq<NodeKey> Selection), HostedCommand> _commands = new();
    private readonly Registrations<Guid, HostedParameter> _parameters = new();

    internal NodeDefinition Definition => _held.Value.Definition;

    internal void Update(NodeDefinition next, Option<HostedNode> parent, bool restoring) => ignore(_held.Swap(prior => (next, restoring ? prior.Owner : parent)));

    // --- [IDENTITY]

    public override Guid TypeId => Definition.Key.Type;

    public override string Id => Definition.Key.Id;

    public override string EnglishName => Definition.Presentation.Caption;

    public override string LocalizedName => Definition.Presentation.Text;

    public override string? ToolTip => Definition.Presentation.Help.ValueUnsafe();

    public override bool IsEqual(ObjectManagerNode node) => NodeKey.Of(node) == Definition.Key;

    // --- [TREE]

    public override ObjectManagerNode? Parent => _held.Value.Owner.ValueUnsafe();

    public override ObjectManagerNode[] Children => _commands.Closed ? [] : extension.Listed(Some(Definition.Key), Some(this));

    public override bool IsSelected => !_commands.Closed && Session.Run(Definition.Selected).IfFail(alternative: false);

    // --- [IMAGES]

    public override Bitmap? Image(Size sz, ObjectManagerImageUsage usage) => Session.Run(Definition.Presentation.Raster(sz)).ToOption().Flatten().ValueUnsafe();

    public override Bitmap? Preview(Size sz) => Session.Run(Definition.Preview.Traverse(preview => preview(sz)).As()).ToOption().Flatten().ValueUnsafe();

    // --- [PARAMETERS]

    public override ObjectManagerNodeQuickAccessProperty[] QuickAccessProperties => _commands.Closed ? [] : [.. Definition.Parameters.Choose(Property)];

    public override ObjectManagerNodeQuickAccessProperty? LookupQuickAccessProperty(Guid property_id)
        => _commands.Closed ? null : Definition.Parameters.Find(parameter => parameter.Id == property_id).Bind(Property).ValueUnsafe();

    public override object? GetParameter(string parameterName)
        => _commands.Closed ? null : Session.Run(Named(parameterName).Traverse(static parameter => parameter.Read).As()).ToOption().Flatten().ValueUnsafe();

    public override bool SetParameter(string parameterName, object value)
        => !_commands.Closed && Named(parameterName).Bind(static parameter => parameter.Write).Exists(write =>
            Session.Run(IO.lift(() => value is Variant variant ? variant.AsObject() : value).Bind(write)).IsSucc);

    public override ObjectManagerNode BeginChange() => this;

    public override bool EndChange() => true;

    private Option<NodeParameter> Named(string name) => Definition.Parameters.Find(parameter => string.Equals(parameter.Name, name, StringComparison.Ordinal));

    private Option<HostedParameter> Property(NodeParameter parameter)
        => _parameters.Open(parameter.Id, () => new HostedParameter(parameter), held => held.Definition = parameter);

    // --- [COMMANDS]

    public override ObjectManagerNodeCommand[] Commands => Commanded(Definition.Entries, [Definition.Key]);

    public override ObjectManagerNodeCommand[] CommandsForNodes(ObjectManagerNode[] nodes)
        => Commanded(Definition.Entries, toSeq(nodes).Map(NodeKey.Of).Strict());

    internal ObjectManagerNodeCommand[] Commanded(Seq<MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>> entries, Seq<NodeKey> keys)
        => [.. entries.Map((entry, order) => _commands.Open((entry.Id, keys),
            () => new HostedCommand(this, entry, keys, order), held => held.Update(entry, order))).Somes()];

    // --- [DRAG_AND_DROP]

    public override bool IsDragable => !_commands.Closed && Definition.Drop.IsSome;

    public override bool WriteToArchive(BinaryArchiveWriter archive)
        => IsDragable && Session.Run(IO.lift(() => archive.WriteString(Id)).Map(_ => !archive.WriteErrorOccured)).IfFail(alternative: false);

    public override bool SupportsDropTarget(ObjectManagerNodeDropTarget dt) => !_commands.Closed && Dropped(dt).IsSome;

    public override bool Drop(ObjectManagerNodeDropTarget dt) => !_commands.Closed && Dropped(dt).Exists(static drop => Session.Run(drop).IsSucc);

    private Option<IO<Unit>> Dropped(ObjectManagerNodeDropTarget target) => Definition.Drop.Bind(drop => drop(new NodeDrop(target.Target, target.Id, target.Document)));

    // --- [VIEWS]

    public override void AddUiSections(ICollapsibleSectionHolder holder)
        => (_commands.Closed ? [] : Definition.Sections)
            .Choose(static section => section.Built(_ => new DocumentSource.Modeless().Use(IO.pure).Map(doc => new RowScope(section.Identity, Some(doc)))))
            .Iter(section => holder.Add(section));

    public override void HighlightInView(DisplayPipeline displayPipeline, uint channel, DisplayPen pen)
        => ignore(Definition.Highlight.Filter(_ => !_commands.Closed).Map(draw => Session.Run(draw(displayPipeline, channel, pen))));

    // --- [CLEANUP]

    protected override void Dispose(bool disposing)
        => ignore(when(disposing, _commands.Close.Ensuring(_parameters.Close)).As().Ensuring(IO.lift(() => base.Dispose(disposing))).RunSafe().IfFail(static error => Session.Failed(error)));
}

file sealed class HostedCommand(HostedNode node, MenuEntry<Func<Seq<NodeKey>, IO<Unit>>> entry, Seq<NodeKey> keys, int order) : ObjectManagerNodeCommand {
    private readonly Atom<(MenuEntry<Func<Seq<NodeKey>, IO<Unit>>> Entry, int Order)> _held = Atom((entry, order));

    private MenuEntry<Func<Seq<NodeKey>, IO<Unit>>> Entry => _held.Value.Entry;

    internal void Update(MenuEntry<Func<Seq<NodeKey>, IO<Unit>>> next, int position) => ignore(_held.Swap(_ => (next, position)));

    private Option<CommandItem<Func<Seq<NodeKey>, IO<Unit>>>> Line => Entry.Item.Filter(_ => Entry.Children.IsEmpty);

    private Option<CommandPresentation> Presentation => Entry.Item.Map(static item => item.Presentation);

    private static bool Holds(Option<Condition<Option<RhinoDoc>>> rule)
        => Session.Run(CommandMenu.ActiveDocument.Bind(doc => Condition.Applies(rule, doc))).IfFail(alternative: false);

    // --- [IDENTITY]

    public override Guid Id => Entry.Id;

    public override string? EnglishName => Presentation.Map(static held => held.Caption).ValueUnsafe();

    public override string? LocalizedName => Presentation.Map(static held => held.Text).ValueUnsafe();

    public override int MenuOrder => _held.Value.Order;

    public override Bitmap? Image(Size sz, ObjectManagerImageUsage usage) => Session.Run(Presentation.Traverse(held => held.Raster(sz)).As()).ToOption().Flatten().Flatten().ValueUnsafe();

    // --- [BEHAVIOR]

    public override bool IsSeparator => Entry.Item.IsNone;

    public override bool IsDefault => Line.Exists(item => node.Definition.Default == Some(item));

    public override bool IsCheckbox => !Entry.Exclusive && Line.Exists(static item => item.Marked.IsSome);

    public override bool IsRadioButton => Entry.Exclusive && Line.Exists(static item => item.Marked.IsSome);

    public override bool SupportsMultipleSelection => !IsSeparator && node.Definition.SupportsMultipleSelection;

    public override ObjectManagerNodeCommand[] SubCommands => node.Commanded(Entry.Children, keys);

    public override bool State => Line.Exists(static item => item.Marked.IsSome && Holds(item.Marked));

    public override bool IsEnabled => Entry.Item.Exists(static item => Holds(item.Enabled));

    public override bool Execute()
        => (keys.Count <= 1 || node.Definition.SupportsMultipleSelection)
            && Line.Exists(item => Holds(item.Enabled) && item.Action.Exists(run => Session.Run(run(keys)).IsSucc));
}

file sealed class HostedParameter(NodeParameter parameter) : ObjectManagerNodeQuickAccessProperty {
    internal NodeParameter Definition { get; set; } = parameter;

    public override Guid Id => Definition.Id;

    public override string DisplayName => Definition.Presentation.Text;

    public override string ParameterName => Definition.Name;

    public override bool Editable => Definition.Write.IsSome;

    public override Variant.Types ParameterType => Session.Run(Definition.Read.Bind(static value => use(() => new Variant(value)).Map(static held => held.Type).Bracket())).IfFail(Variant.Types.Null);

    public override Bitmap? Image(Size s, ObjectManagerImageUsage usage) => Session.Run(Definition.Presentation.Raster(s)).ToOption().Flatten().ValueUnsafe();
}
