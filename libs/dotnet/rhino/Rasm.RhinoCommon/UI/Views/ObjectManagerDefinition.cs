using System.Drawing;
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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NodeKey(Guid Type, string Id);

public sealed record NodeDrop(ObjectManagerNodeDropTarget.ObjectManagerNodeDropTargets Target, Guid Id, uint Document);

public sealed record NodeParameter(Guid Id, string Name, CommandPresentation Presentation, IO<object> Read) {
    public Option<Func<object, IO<Unit>>> Write { get; init; }
}

public sealed record NodeDefinition(NodeKey Key, CommandPresentation Presentation) {
    public Option<Func<Size, IO<Bitmap>>> Preview { get; init; }
    public Seq<NodeParameter> Parameters { get; init; }
    public Option<CommandItem<Func<Seq<NodeKey>, IO<Unit>>>.Run> Default { get; init; }
    public Seq<Seq<CommandItem<Func<Seq<NodeKey>, IO<Unit>>>>> Commands { get; init; }
    public IO<bool> Selected { get; init; } = IO.pure(value: false);
    public Option<Func<NodeDrop, Option<IO<Unit>>>> Drop { get; init; }
    public Seq<HostView.Section> Sections { get; init; }
    public Option<Func<DisplayPipeline, uint, DisplayPen, IO<Unit>>> Highlight { get; init; }
    public bool SupportsMultipleSelection { get; init; } = true;

    internal Seq<MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>> Entries
        => MenuEntry.Projected(
            Uuid.NewNameBased(Key.Type, Key.Id),
            Default.ToSeq().Map(static run => Seq<CommandItem<Func<Seq<NodeKey>, IO<Unit>>>>(run)) + Commands,
            "command");
}

public sealed record ObjectManagerDefinition(CommandPresentation Presentation, Func<Option<NodeKey>, IO<Seq<NodeDefinition>>> Children) {
    public Func<NodeKey, IO<Option<NodeDefinition>>> Find { get; init; } = static _ => IO.pure(Option<NodeDefinition>.None);

    internal IO<Unit> Registered
        => (from product in IO.lift(static () => Session.Product)
            from extension in Scopes.Acquired(IO.lift(() => new HostedExtension(this, product)), static held => IO.lift(held.Dispose).OnMainThread)
            from registered in Scopes.Acquired(
                IO.lift(() => ObjectManager.RegisterExtension(extension)),
                _ => IO.lift(() => ObjectManager.UnregisterExtension(extension.Id)).OnMainThread)
            select unit).Scoped().OnMainThread;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedExtension(ObjectManagerDefinition definition, Guid plugIn) : ObjectManagerExtension {

    // --- [STATE]

    private readonly AtomHashMap<NodeKey, Lazy<HostedNode>> _nodes = AtomHashMap<NodeKey, Lazy<HostedNode>>();
    private readonly Atom<bool> _disposed = Atom(value: false);

    // --- [IDENTITY]

    public override Guid PlugInId => plugIn;

    public override Guid Id => Uuid.NewNameBased(plugIn, definition.Presentation.Name);

    public override string EnglishName => definition.Presentation.Caption;

    public override string LocalizedName => definition.Presentation.Text;

    // --- [NODES]

    public override ObjectManagerNode[] ChildNodes(ObjectManagerNode node)
        => _disposed.Value
            ? []
            : Optional(node).Map(static held => new NodeKey(held.TypeId, held.Id)) switch {
                var parent when parent.Exists(_nodes.ContainsKey) => [],
                var parent => Listed(parent, None),
            };

    public override ObjectManagerNode? CreateNodeFromArchive(Guid type, BinaryArchiveWriter archive)
        => _disposed.Value
            ? null
            : Session.Run(
                    from reader in IO.lift(() => new BinaryArchiveReader(archive.NonConstPointer()))
                    from id in IO.lift(() => reader.ReadString())
                    from read in IO.lift(() => Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, type))
                    from found in definition.Find(new NodeKey(type, id))
                    select found.Map(held => _nodes.Find(held.Key).Map(static node => node.Value).IfNone(() => Hosted(held, None))))
                .ToOption()
                .Flatten()
                .ValueUnsafe();

    internal ObjectManagerNode[] Listed(Option<NodeKey> parent, Option<HostedNode> owner)
        => _disposed.Value ? [] : [.. Session.Run(definition.Children(parent)).IfFail([]).Map(child => Hosted(child, owner))];

    private HostedNode Hosted(NodeDefinition node, Option<HostedNode> owner)
        => _nodes.FindOrAdd(node.Key, () => new Lazy<HostedNode>(() => new HostedNode(this, node, owner))).Value.Restated(node, owner);

    protected override void Dispose(bool disposing)
        => when(disposing, _disposed.SwapIO(static _ => true).Bind(_ => IO.lift(() =>
                toSeq(_nodes.Values).Choose(static node => node.IsValueCreated ? Some(node.Value) : None).Iter(static node => node.Dispose()))))
            .As().Ensuring(IO.lift(() => base.Dispose(disposing))).Run();
}

internal sealed class HostedNode(HostedExtension extension, NodeDefinition definition, Option<HostedNode> owner) : ObjectManagerNode {

    // --- [STATE]

    private readonly Atom<(NodeDefinition Definition, Option<HostedNode> Owner)> _held = Atom((definition, owner));
    private readonly AtomHashMap<(Guid Id, Seq<NodeKey> Selection), Lazy<HostedCommand>> _commands = AtomHashMap<(Guid Id, Seq<NodeKey> Selection), Lazy<HostedCommand>>();
    private readonly AtomHashMap<Guid, Lazy<HostedParameter>> _parameters = AtomHashMap<Guid, Lazy<HostedParameter>>();
    private readonly Atom<bool> _disposed = Atom(value: false);

    internal NodeDefinition Definition => _held.Value.Definition;

    internal HostedNode Restated(NodeDefinition next, Option<HostedNode> parent) => ignore(_held.Swap(_ => (next, parent))).Return(this);

    // --- [IDENTITY]

    public override Guid TypeId => Definition.Key.Type;

    public override string Id => Definition.Key.Id;

    public override string EnglishName => Definition.Presentation.Caption;

    public override string LocalizedName => Definition.Presentation.Text;

    public override string? ToolTip => Definition.Presentation.Help.ValueUnsafe();

    public override bool IsEqual(ObjectManagerNode node) => node.TypeId == TypeId && string.Equals(node.Id, Id, StringComparison.Ordinal);

    // --- [TREE]

    public override ObjectManagerNode? Parent => _held.Value.Owner.ValueUnsafe();

    public override ObjectManagerNode[] Children => _disposed.Value ? [] : extension.Listed(Some(Definition.Key), Some(this));

    public override bool IsSelected => !_disposed.Value && Session.Run(Definition.Selected).IfFail(alternative: false);

    // --- [IMAGES]

    public override Bitmap? Image(Size sz, ObjectManagerImageUsage usage) => Session.Run(Definition.Presentation.Raster(sz)).ToOption().Flatten().ValueUnsafe();

    public override Bitmap? Preview(Size sz) => Session.Run(Definition.Preview.Traverse(preview => preview(sz)).As()).ToOption().Flatten().ValueUnsafe();

    // --- [PARAMETERS]

    public override ObjectManagerNodeQuickAccessProperty[] QuickAccessProperties => _disposed.Value ? [] : [.. Definition.Parameters.Map(Property)];

    public override ObjectManagerNodeQuickAccessProperty? LookupQuickAccessProperty(Guid property_id)
        => _disposed.Value ? null : Definition.Parameters.Find(parameter => parameter.Id == property_id).Map(Property).ValueUnsafe();

    public override object? GetParameter(string parameterName)
        => _disposed.Value ? null : Session.Run(Named(parameterName).Traverse(static parameter => parameter.Read).As()).ToOption().Flatten().ValueUnsafe();

    public override bool SetParameter(string parameterName, object value)
        => !_disposed.Value && Session.Run(Named(parameterName).Bind(static parameter => parameter.Write).Traverse(write => write(value switch {
            Variant variant => variant.AsObject(),
            _ => value,
        })).As())
            .Exists(static written => written.IsSome);

    public override ObjectManagerNode BeginChange() => this;

    public override bool EndChange() => true;

    private Option<NodeParameter> Named(string name) => Definition.Parameters.Find(parameter => string.Equals(parameter.Name, name, StringComparison.Ordinal));

    private HostedParameter Property(NodeParameter parameter) => _parameters.FindOrAdd(parameter.Id, () => new Lazy<HostedParameter>(() => new HostedParameter(parameter))).Value.Restated(parameter);

    // --- [COMMANDS]

    public override ObjectManagerNodeCommand[] Commands => Commanded(Definition.Entries, [Definition.Key]);

    public override ObjectManagerNodeCommand[] CommandsForNodes(ObjectManagerNode[] nodes)
        => Commanded(Definition.Entries, toSeq(nodes).Map(static node => new NodeKey(node.TypeId, node.Id)).Strict());

    internal ObjectManagerNodeCommand[] Commanded(Seq<MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>> entries, Seq<NodeKey> keys)
        => _disposed.Value
            ? []
            : [.. entries.Map((entry, order) => _commands.FindOrAdd((entry.Id, keys),
                () => new Lazy<HostedCommand>(() => new HostedCommand(this, entry, keys, order))).Value.Restated(entry, order))];

    // --- [DRAG_AND_DROP]

    public override bool IsDragable => !_disposed.Value && Definition.Drop.IsSome;

    public override bool WriteToArchive(BinaryArchiveWriter archive)
        => IsDragable && Session.Run(IO.lift(() => archive.WriteString(Id)).Map(_ => !archive.WriteErrorOccured)).IfFail(alternative: false);

    public override bool SupportsDropTarget(ObjectManagerNodeDropTarget dt) => !_disposed.Value && Dropped(dt).IsSome;

    public override bool Drop(ObjectManagerNodeDropTarget dt) => !_disposed.Value && Dropped(dt).Exists(static drop => Session.Run(drop).IsSucc);

    private Option<IO<Unit>> Dropped(ObjectManagerNodeDropTarget target) => Definition.Drop.Bind(drop => drop(new NodeDrop(target.Target, target.Id, target.Document)));

    // --- [VIEWS]

    public override void AddUiSections(ICollapsibleSectionHolder holder)
        => (_disposed.Value ? [] : Definition.Sections).Filter(static section => section.Presentation.Platforms.IsCurrent)
            .Iter(section => holder.Add(new DefinedSection(section, _ =>
            new DocumentSource.Modeless().Use(doc => HostedView.Opened(section, new RowScope(section.Identity, Some(doc), new CommitMode.Immediate()))))));

    public override void HighlightInView(DisplayPipeline displayPipeline, uint channel, DisplayPen pen)
        => ignore(Definition.Highlight.Filter(_ => !_disposed.Value).Map(draw => Session.Run(draw(displayPipeline, channel, pen))));

    protected override void Dispose(bool disposing)
        => when(disposing, _disposed.SwapIO(static _ => true).Bind(_ => IO.lift(() =>
                (toSeq(_commands.Values).Choose(static command => command.IsValueCreated ? Some<IDisposable>(command.Value) : None)
                    + toSeq(_parameters.Values).Choose(static parameter => parameter.IsValueCreated ? Some<IDisposable>(parameter.Value) : None))
                    .Iter(static held => held.Dispose()))))
            .As().Ensuring(IO.lift(() => base.Dispose(disposing))).Run();
}

internal sealed class HostedCommand(HostedNode node, MenuEntry<Func<Seq<NodeKey>, IO<Unit>>> entry, Seq<NodeKey> keys, int order) : ObjectManagerNodeCommand {

    // --- [STATE]

    private readonly Atom<(MenuEntry<Func<Seq<NodeKey>, IO<Unit>>> Entry, int Order)> _held = Atom((entry, order));

    private MenuEntry<Func<Seq<NodeKey>, IO<Unit>>> Entry => _held.Value.Entry;

    internal HostedCommand Restated(MenuEntry<Func<Seq<NodeKey>, IO<Unit>>> next, int position) => ignore(_held.Swap(_ => (next, position))).Return(this);

    private static IO<Option<RhinoDoc>> Document
        => new DocumentSource.Modeless().Use(static doc => IO.pure(Some(doc))) | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<RhinoDoc>.None));

    private Option<CommandPresentation> Presentation
        => Entry switch {
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item { Run.Presentation: var presentation } => Some(presentation),
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Submenu { Menu.Presentation: var presentation } => Some(presentation),
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Separator => None,
        };

    private static bool Holds(Option<Condition<Option<RhinoDoc>>> rule, bool absent)
        => Session.Run(Document.Bind(doc => rule.Map(held => held.Holds(doc)).IfNone(IO.pure(absent)))).IfFail(alternative: false);

    // --- [IDENTITY]

    public override Guid Id => Entry.Id;

    public override string? EnglishName => Presentation.Map(static held => held.Caption).ValueUnsafe();

    public override string? LocalizedName => Presentation.Map(static held => held.Text).ValueUnsafe();

    public override int MenuOrder => _held.Value.Order;

    public override Bitmap? Image(Size sz, ObjectManagerImageUsage usage) => Session.Run(Presentation.Traverse(held => held.Raster(sz)).As()).ToOption().Flatten().Flatten().ValueUnsafe();

    // --- [KINDS]

    public override bool IsSeparator => Entry is MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Separator;

    public override bool IsDefault => Entry is MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item { Run: var run } && node.Definition.Default.Exists(held => held == run);

    public override bool IsCheckbox => Entry is MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item { Run.Marked.IsSome: true } item && item.Mark == MenuMark.Check;

    public override bool IsRadioButton => Entry is MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item { Run.Marked.IsSome: true } item && item.Mark == MenuMark.Radio;

    public override bool SupportsMultipleSelection => !IsSeparator && node.Definition.SupportsMultipleSelection;

    public override ObjectManagerNodeCommand[] SubCommands
        => Entry switch {
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Submenu { Children: var children } => node.Commanded(children, keys),
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item or MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Separator => [],
        };

    // --- [STATE_READS]

    public override bool State
        => Entry switch {
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item { Run.Marked: var marked } => Holds(marked, absent: false),
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Submenu or MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Separator => false,
        };

    public override bool IsEnabled
        => Entry switch {
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item { Run.Enabled: var enabled } => Holds(enabled, absent: true),
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Submenu { Menu.Enabled: var enabled } => Holds(enabled, absent: true),
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Separator => false,
        };

    // --- [EXECUTION]

    public override bool Execute()
        => Entry switch {
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item { Run: var run } when (keys.Count <= 1 || node.Definition.SupportsMultipleSelection) && Holds(run.Enabled, absent: true) =>
                Session.Run(run.Action(keys)).IsSucc,
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Submenu or MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Separator => false,
            MenuEntry<Func<Seq<NodeKey>, IO<Unit>>>.Item => false,
        };
}

internal sealed class HostedParameter(NodeParameter parameter) : ObjectManagerNodeQuickAccessProperty {

    // --- [STATE]

    private readonly Atom<NodeParameter> _held = Atom(parameter);

    internal HostedParameter Restated(NodeParameter next) => ignore(_held.Swap(_ => next)).Return(this);

    // --- [FACTS]

    public override Guid Id => _held.Value.Id;

    public override string DisplayName => _held.Value.Presentation.Text;

    public override string ParameterName => _held.Value.Name;

    public override bool Editable => _held.Value.Write.IsSome;

    public override Variant.Types ParameterType => Session.Run(_held.Value.Read.Bind(static value => use(() => new Variant(value)).Map(static held => held.Type).Bracket())).IfFail(Variant.Types.Null);

    public override Bitmap? Image(Size s, ObjectManagerImageUsage usage) => Session.Run(_held.Value.Presentation.Raster(s)).ToOption().Flatten().ValueUnsafe();
}
