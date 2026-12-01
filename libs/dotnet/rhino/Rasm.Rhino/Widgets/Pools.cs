using System.Buffers;
using System.Collections.Generic;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Rhino.Display;
using Rasm.Rhino.UI.Numeric;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.Rhino.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class Pool : IDisposable {
    public abstract void Clear();

    public abstract bool Same(Pool other);

    public abstract void Dispose();

    public static bool Equal<T>(in T left, in T right) where T : unmanaged =>
        MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in left)).SequenceEqual(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in right)));
}

internal sealed class Pool<T> : Pool where T : unmanaged {

    // --- [ROWS]

    private readonly ArrayPoolBufferWriter<T> rows = new();

    public ReadOnlySpan<T> Rows => rows.WrittenSpan;

    public uint Add(T row) {
        rows.Write(row);
        return (uint)rows.WrittenCount - 1u;
    }

    public RasmRhinoRange Add(ReadOnlySpan<T> added) {
        RasmRhinoRange range = new() { first = (uint)rows.WrittenCount, count = (uint)added.Length };
        rows.Write(added);
        return range;
    }

    public RasmRhinoRange Add<TSource>(Seq<TSource> sources, Func<TSource, T> row) {
        using SpanOwner<T> lowered = SpanOwner<T>.Allocate(sources.Count);
        int at = 0;
        foreach (TSource source in sources)
            lowered.Span[at++] = row(source);
        return Add(lowered.Span);
    }

    public uint Interned(T row) {
        for (int at = 0; at < rows.WrittenCount; at++)
            if (Equal(Rows[at], row))
                return (uint)at;
        return Add(row);
    }

    public Span<T> Reserve(int count) {
        Span<T> reserved = rows.GetSpan(count)[..count];
        rows.Advance(count);
        return reserved;
    }

    // --- [LIFECYCLE]

    public override void Clear() => rows.Clear();

    public override bool Same(Pool other) => other is Pool<T> held && MemoryMarshal.AsBytes(Rows).SequenceEqual(MemoryMarshal.AsBytes(held.Rows));

    public override void Dispose() => rows.Dispose();
}

[SupportedOSPlatform("macos27.0")]
internal sealed unsafe class DisplayPools(AtomHashMap<DisplayImage.Pixels, RasmRhinoHandle> images) : IDisposable {

    // --- [POOLS]

    public Pool<RasmRhinoComponent> Components { get; } = new();

    public Pool<double> Values { get; } = new();

    public Pool<RasmRhinoOperation> Operations { get; } = new();

    public Pool<RasmRhinoScalar> Scalars { get; } = new();

    public Pool<RasmRhinoPiece> Pieces { get; } = new();

    public Pool<RasmRhinoFormat> Formats { get; } = new();

    public Pool<RasmRhinoGraduation> Graduations { get; } = new();

    public Pool<RasmRhinoStop> Stops { get; } = new();

    public Pool<RasmRhinoGradient> Gradients { get; } = new();

    public Pool<RasmRhinoStyle> Styles { get; } = new();

    public Pool<RasmRhinoFont> Fonts { get; } = new();

    public Pool<RasmRhinoReadingRun> Readings { get; } = new();

    public Pool<RasmRhinoRail> Rails { get; } = new();

    public Pool<RasmRhinoMotion> Motions { get; } = new();

    public Pool<RasmRhinoJoin> Joins { get; } = new();

    public Pool<RasmRhinoDrag> Drags { get; } = new();

    public Pool<RasmRhinoPrimitive> Primitives { get; } = new();

    public Pool<RasmRhinoPart> Parts { get; } = new();

    public Pool<RasmRhinoCell> Cells { get; } = new();

    public Pool<RasmRhinoPanel> Panels { get; } = new();

    public Pool<RasmRhinoKeyEdit> Keys { get; } = new();

    public Pool<Guid> Objects { get; } = new();

    public Pool<RasmRhinoRange> Texts { get; } = new();

    public Pool<char> Characters { get; } = new();

    private Pool[] All =>
        field ??= [Components, Values, Operations, Scalars, Pieces, Formats, Graduations, Stops, Gradients, Styles, Fonts, Readings, Rails, Motions, Joins, Drags, Primitives, Parts, Cells, Panels, Keys, Objects, Texts, Characters];

    // --- [STATE]

    private static readonly Measure<(double First, double Second)> Cell =
        Measures.Number(new NumberRange(0d, double.MaxValue), new ValueFormat.Number()) switch {
            var side => side.Zip(side),
        };

    private readonly List<CommonObject> retired = [];
    private Lowering lowering = new();
    private RasmRhinoDisplayList header;

    private sealed class Lowering {
        public List<Measure> Declared { get; } = [];
        public List<WidgetSheet> Sheets { get; } = [];
        public List<(Part Part, int Sheet, bool Panel)> Laid { get; } = [];
        public List<(uint Style, uint Readout, uint Label)> Styled { get; } = [];
        public List<(Panel Panel, int Sheet, WidgetSheet Chain)> Panelled { get; } = [];
        public List<(uint Style, Seq<(uint Row, uint Caption)> Rows)> Panes { get; } = [];
        public List<HashMap<(KeyboardKey Key, ModifierKey Modifier), StateEdit>> Pressed { get; } = [];
        public Queue<(uint Component, int First, int Count)> Drawn { get; } = new();
        public Dictionary<Part, uint> Indices { get; } = new(ReferenceEqualityComparer.Instance);
        public Dictionary<(int Sheet, WidgetRole Role, Option<uint> Series, WidgetLook Own, bool Panel), uint> Requests { get; } = new();
        public List<(WidgetLook Look, bool Panel)> Requested { get; } = [];
        public Dictionary<UInt128, uint> Tabled { get; } = new();
        public List<(RasmRhinoStyle First, RasmRhinoStyle Alternate)> Tables { get; } = [];
        public Dictionary<Primitive.Built, GeometryBase> Built { get; } = new(ReferenceEqualityComparer.Instance);
        public List<Crossing> Crossings { get; } = [];
        public Dictionary<CommonObject, uint> Crossed { get; } = new(ReferenceEqualityComparer.Instance);
        public Dictionary<string, RasmRhinoRange> Strings { get; } = new(StringComparer.Ordinal);
        public Dictionary<(ValueFormat Format, int Digits), uint> Formats { get; } = new();
        public Dictionary<Rail, uint> Rails { get; } = new(ReferenceEqualityComparer.Instance);
        public List<Error> Faults { get; } = [];
    }

    private sealed record Crossing(CommonObject Held, nint Pointer, Option<uint> Crc, bool Owned) {
        public bool Keeps(Crossing prior) => ReferenceEquals(Held, prior.Held) && (Owned || (Crc.IsSome && Crc == prior.Crc));
    }

    // --- [TABLES]

    private static readonly Seq<(ModifierKey Modifier, NSEventModifierMask Mask)> Modifiers = [
        (ModifierKey.MacCommand, NSEventModifierMask.CommandKeyMask),
        (ModifierKey.Shift, NSEventModifierMask.ShiftKeyMask),
        (ModifierKey.Alt, NSEventModifierMask.AlternateKeyMask),
        (ModifierKey.MacControl, NSEventModifierMask.ControlKeyMask),
    ];

    private static readonly Seq<(Func<DragPermits, bool> Holds, RasmRhinoDragFlagBits Flag)> Permissions = [
        (static held => held.ObjectSnap, RasmRhinoDragFlagBits.ObjectSnap),
        (static held => held.Ortho, RasmRhinoDragFlagBits.Ortho),
        (static held => held.TrackingLine, RasmRhinoDragFlagBits.TrackingLine),
        (static held => held.From, RasmRhinoDragFlagBits.From),
        (static held => held.Tab, RasmRhinoDragFlagBits.Tab),
        (static held => held.CurveMarks, RasmRhinoDragFlagBits.CurveMarks),
        (static held => held.OffObject, RasmRhinoDragFlagBits.OffObject),
    ];

    private static readonly Seq<(Func<Primitive.Ruler, bool> Holds, RasmRhinoRulerFlagBits Flag)> Markings = [
        (static held => held.Labeled, RasmRhinoRulerFlagBits.Labels),
        (static held => held.Turned, RasmRhinoRulerFlagBits.Turned),
        (static held => held.Snaps, RasmRhinoRulerFlagBits.Snaps),
    ];

    private static uint Masked(ModifierKey modifier) => Modifiers.Fold(0u, (mask, row) => modifier.HasFlag(row.Modifier) ? mask | (uint)row.Mask : mask);

    // --- [LOWERING]

    public uint Declared(Measure measure) {
        uint first = (uint)lowering.Declared.Sum(static held => held.Components.Count);
        lowering.Declared.Add(measure);
        return first;
    }

    public IO<Unit> Lowered(Widget widget, WidgetPresence presence, WidgetHost host, RasmRhinoPresenceFlagBits stated, double refresh) =>
        from expanded in IO.lift(() => Expand(widget, presence))
        from built in toSeq(lowering.Laid.SelectMany(static entry => entry.Part.Primitives).OfType<Primitive.Built>().Distinct())
            .TraverseM(static held => held.Build.Map(geometry => (Held: held, Geometry: geometry))).As()
        from held in IO.lift(() => built.Iter(made => lowering.Built[made.Held] = made.Geometry))
        from acquired in toSeq(lowering.Laid.SelectMany(static entry => entry.Part.Primitives).OfType<Primitive.Image>().Select(static image => image.Of).OfType<DisplayImage.Pixels>().Distinct())
            .TraverseM(pixels => images.Find(pixels).Match(Some: static handle => IO.pure(handle), None: () => pixels.Acquire().Map(handle => images.FindOrAdd(pixels, handle)))).As()
        from backdrops in Looks.Backdrops(toSeq(lowering.Requested).Map(static request => request.Look))
        from rows in IO.lift(() => Resolve(backdrops))
        from written in IO.lift(() => Write(presence, host, stated, refresh, backdrops.First, rows))
        from checked in lowering.Faults.Count == 0 ? IO.pure(written) : IO.fail<Unit>(Error.Many(toSeq(lowering.Faults)))
        select checked;

    public RasmRhinoScalar Lowered(Scalar scalar) {
        if (scalar is Scalar.Constant constant)
            return new RasmRhinoScalar { constant = constant.Value };
        uint first = (uint)Operations.Rows.Length;
        Emit(scalar);
        return new RasmRhinoScalar { program = new RasmRhinoRange { first = first, count = (uint)Operations.Rows.Length - first } };
    }

    public RasmRhinoPlace Lowered(Place place) => new() { x = Lowered(place.X), y = Lowered(place.Y), z = Lowered(place.Z) };

    public RasmRhinoRange Lowered(string text) =>
        text.Length == 0 ? default
        : lowering.Strings.TryGetValue(text, out RasmRhinoRange held) ? held
        : lowering.Strings[text] = Characters.Add(text.AsSpan());

    public uint Lowered(GeometryBase geometry) => Crossed(geometry, owned: false);

    private RasmRhinoRange Lowered(Seq<Scalar> run) => Scalars.Add(run, Lowered);

    private RasmRhinoRange Lowered(Seq<Place> places) => Lowered(places.Bind(static place => Seq(place.X, place.Y, place.Z)));

    private void Emit(Scalar scalar) =>
        scalar.Switch(
            this,
            constant: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.Constant, constant = held.Value }),
            read: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = held.Kind, component = held.Of.First + (uint)held.At }),
            placed: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.Placed, component = pools.Index(held.Of), axis = (uint)held.Axis }),
            state: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.State, component = pools.Index(held.Of) }),
            applied: static (pools, held) => {
                pools.Emit(held.Left);
                pools.Emit(held.Right);
                pools.Operations.Add(new RasmRhinoOperation { kind = held.Operation });
            },
            uniform: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = held.Kind, component = Masked(held.Modifier) }));

    private uint Index(Part part) {
        if (lowering.Indices.TryGetValue(part, out uint at))
            return at;
        lowering.Faults.Add(Fault.Of(RhinoReason.Missing, part));
        return 0u;
    }

    // --- [EXPANSION]

    private Unit Expand(Widget widget, WidgetPresence presence) {
        Expand(widget, WidgetSheet.Base.Combine(widget.Sheet), presence.Sheet, panel: false);
        for (int at = 0; at < lowering.Panelled.Count; at++)
            foreach (PanelField.Drawn drawn in lowering.Panelled[at].Panel.Rows.SelectMany(static row => row.Fields).OfType<PanelField.Drawn>())
                Expand(drawn, lowering.Panelled[at].Chain, presence.Sheet);
        for (int at = 0; at < lowering.Laid.Count; at++)
            lowering.Indices.TryAdd(lowering.Laid[at].Part, (uint)at);
        lowering.Styled.AddRange(lowering.Laid.Select(entry => Requested(entry.Part, entry.Sheet, entry.Panel)));
        lowering.Panes.AddRange(lowering.Panelled.Select(entry => (
            Requested(entry.Sheet, entry.Panel.Role, None, WidgetLook.Empty, panel: true),
            entry.Panel.Rows.Map(row => (Requested(entry.Sheet, row.Role, None, WidgetLook.Empty, panel: true), Requested(entry.Sheet, row.Fields.IsEmpty ? row.Role : WidgetRole.Caption, None, WidgetLook.Empty, panel: true))))));
        return unit;
    }

    private void Expand(Widget widget, WidgetSheet chain, WidgetSheet over, bool panel) {
        int sheet = lowering.Sheets.Count;
        lowering.Sheets.Add(chain.Combine(over));
        lowering.Laid.AddRange(widget.Parts.Map(part => (part, sheet, panel)));
        lowering.Pressed.Add(widget.Pressed);
        lowering.Panelled.AddRange(widget.Panels.Map(held => (held, sheet, chain)));
    }

    private void Expand(PanelField.Drawn drawn, WidgetSheet chain, WidgetSheet over) {
        uint component = Declared(Cell);
        Values.Reserve(Cell.Components.Count).Clear();
        Parameter<(double First, double Second)> size = new(Cell, component, string.Empty);
        Widget cell = drawn.Of(new CellSize(size[0], size[1]));
        lowering.Drawn.Enqueue((component, lowering.Laid.Count, cell.Parts.Count));
        Expand(cell, chain.Combine(cell.Sheet), over, panel: true);
    }

    // --- [LOOKS]

    private (uint Style, uint Readout, uint Label) Requested(Part part, int sheet, bool panel) =>
        Requested(sheet, part.Role, part.Series, part.Look, panel) switch {
            var style => (
                style,
                part.Readout.IsSome ? Requested(sheet, WidgetRole.Readout, part.Series, WidgetLook.Empty, panel) : style,
                part.Primitives.Exists(static primitive => primitive is Primitive.Ruler) ? Requested(sheet, WidgetRole.TickLabel, part.Series, WidgetLook.Empty, panel) : style),
        };

    private uint Requested(int sheet, WidgetRole role, Option<uint> series, WidgetLook own, bool panel) {
        if (lowering.Requests.TryGetValue((sheet, role, series, own, panel), out uint at))
            return at;
        lowering.Requested.Add((lowering.Sheets[sheet][role, series].Combine(own), panel));
        return lowering.Requests[(sheet, role, series, own, panel)] = (uint)lowering.Requested.Count - 1u;
    }

    private Fin<Seq<uint>> Resolve((Backdrop First, Backdrop Alternate) backdrops) =>
        toSeq(lowering.Requested).TraverseM(request =>
            from first in this.Style(request.Look, backdrops.First, Ground(backdrops.First, request.Panel))
            from alternate in this.Style(request.Look, backdrops.Alternate, Ground(backdrops.Alternate, request.Panel))
            select Tabled(first, alternate)).As();

    private uint Tabled(RasmRhinoStyle first, RasmRhinoStyle alternate) {
        XxHash128 digest = new();
        digest.Append(MemoryMarshal.AsBytes(new ReadOnlySpan<RasmRhinoStyle>(in first)));
        digest.Append(MemoryMarshal.AsBytes(new ReadOnlySpan<RasmRhinoStyle>(in alternate)));
        UInt128 key = digest.GetCurrentHashAsUInt128();
        if (lowering.Tabled.TryGetValue(key, out uint at))
            return at;
        lowering.Tables.Add((first, alternate));
        return lowering.Tabled[key] = (uint)lowering.Tables.Count - 1u;
    }

    private static Unicolour Ground(Backdrop backdrop, bool panel) => panel ? backdrop.Panel : backdrop.View;

    // --- [ROWS]

    private Unit Write(WidgetPresence presence, WidgetHost host, RasmRhinoPresenceFlagBits stated, double refresh, Backdrop first, Seq<uint> rows) {
        for (int position = 0; position < lowering.Declared.Count; position++) {
            bool locked = presence.Locked.Exists(held => held == position);
            Components.Add(lowering.Declared[position].Components, component => Lowered(component, locked));
        }
        for (int at = 0; at < lowering.Laid.Count; at++) {
            (Part part, int _, bool panel) = lowering.Laid[at];
            (uint style, uint readout, uint label) = lowering.Styled[at];
            Parts.Add(Lowered(part, (rows[(int)style], rows[(int)readout], rows[(int)label]), Ground(first, panel), first));
        }
        for (int at = 0; at < lowering.Panelled.Count; at++)
            Lowered(lowering.Panelled[at].Panel, lowering.Panes[at].Style, lowering.Panes[at].Rows, rows);
        foreach (HashMap<(KeyboardKey Key, ModifierKey Modifier), StateEdit> pressed in lowering.Pressed)
            foreach (((KeyboardKey key, ModifierKey modifier), StateEdit edit) in pressed)
                Keys.Add(new RasmRhinoKeyEdit { key = (uint)key, modifiers = Masked(modifier), edit = edit.Index });
        bool alternates = lowering.Tables.Exists(static pair => !Pool.Equal(pair.First, pair.Alternate));
        Styles.Add(toSeq(lowering.Tables), static pair => pair.First);
        if (alternates)
            Styles.Add(toSeq(lowering.Tables), static pair => pair.Alternate);
        (string singular, string plural) = host.Switch(overlay: static _ => (string.Empty, string.Empty), resident: static held => (held.Singular, held.Plural));
        header = new RasmRhinoDisplayList {
            refresh = refresh,
            scale = double.Max(presence.Scale, 0.25d),
            singular = Lowered(singular),
            plural = Lowered(plural),
            presence = stated | (presence.Visible ? 0 : RasmRhinoPresenceFlagBits.Hidden) | (presence.Enabled ? 0 : RasmRhinoPresenceFlagBits.Disabled) | (first.Dark ? RasmRhinoPresenceFlagBits.Dark : 0),
            alternate = alternates ? (uint)lowering.Tables.Count : 0u,
        };
        foreach (CommonObject held in retired.Where(held => !lowering.Crossed.ContainsKey(held)))
            held.Dispose();
        retired.Clear();
        return unit;
    }

    private RasmRhinoComponent Lowered(MeasureComponent component, bool locked) =>
        new() {
            range = new Interval(component.Range.Low, component.Range.High),
            soft = component.Visible,
            increment = component.Range.Step.IfNone(() => component.Range.Stepped(component.Range.Low, 1d) - component.Range.Low),
            origin = component.Range.Origin.IfNone(component.Range.Low),
            rest = Lowered(component.Range.Rest.Map(static rest => (Scalar)rest).ToSeq()),
            format = Lowered(component.Format, component.Range.Decimals.IfNone(-1)),
            flags = (component.Range.Scale == NumberScale.Logarithmic ? RasmRhinoComponentFlagBits.Logarithmic : 0)
                | (component.Adaptive ? RasmRhinoComponentFlagBits.Adaptive : 0)
                | (locked ? RasmRhinoComponentFlagBits.Locked : 0),
        };

    private uint Lowered(ValueFormat format, int digits) =>
        lowering.Formats.TryGetValue((format, digits), out uint at) ? at
        : lowering.Formats[(format, digits)] = Formats.Add(format.Switch(
            (Pools: this, Row: new RasmRhinoFormat { factor = 1d, dimension = 1, digits = digits }),
            length: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Length, dimension = held.Dimension },
            angle: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Angle, angle = held.Display },
            number: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Number, factor = held.Factor, suffix = state.Pools.Lowered(held.Suffix) },
            split: static (state, held) => state.Row with {
                kind = RasmRhinoFormatKind.Split,
                pieces = state.Pools.Pieces.Add(held.Pieces, piece => new RasmRhinoPiece { radix = piece.Radix, separator = state.Pools.Lowered(piece.Separator), padding = piece.Padding }),
            },
            item: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Item, items = state.Pools.Texts.Add(held.Labels, state.Pools.Lowered) }));

    private RasmRhinoRange Lowered(Reading reading) =>
        Readings.Add(reading.Runs, run => run.Switch(
            this,
            text: static (pools, held) => new RasmRhinoReadingRun { kind = RasmRhinoReadingKind.Text, text = pools.Lowered(held.Value) },
            value: static (pools, held) => new RasmRhinoReadingRun {
                kind = RasmRhinoReadingKind.Value,
                value = pools.Lowered(held.Of),
                format = pools.Lowered(held.Format, held.Of is Scalar.Read { Of: var parameter, At: var at } ? parameter.Measure.Components[at].Range.Decimals.IfNone(-1) : -1),
            },
            displacement: static (_, _) => new RasmRhinoReadingRun { kind = RasmRhinoReadingKind.Displacement }));

    // --- [PARTS]

    private RasmRhinoPart Lowered(Part part, (uint Style, uint Readout, uint Label) styled, Unicolour on, Backdrop backdrop) =>
        Framed(part.Frame) with {
            shown = Lowered(part.Shown.IfNone(1d)),
            repeat = Lowered(part.Repeat.Map(static held => held.Count).IfNone(1d)),
            repeat_offset = Lowered(part.Repeat.Map(static held => held.Offset).IfNone(Point3d.Origin)),
            repeat_turn = Lowered(part.Repeat.Map(static held => held.Turn).IfNone(0d)),
            input = Lowered(part.Input),
            primitives = Primitives.Add(part.Primitives, primitive => Lowered(primitive, styled.Label, on, backdrop)),
            motions = Motions.Add(part.Motions, Lowered),
            readout = part.Readout.Map(Lowered).IfNone(default(RasmRhinoRange)),
            tooltip = Lowered(part.Tooltip.IfNone(() => Held(part.Input).Map(static held => held.Caption).IfNone(string.Empty))),
            step = Indexed(part.Step || Held(part.Input), static held => held.First),
            secondary = Indexed(part.Secondary, static held => held.Index),
            group = part.Group.Match(Some: Index, None: () => Index(part)),
            style = styled.Style,
            readout_style = styled.Readout,
            disabled = Convert.ToByte(!part.Enabled),
        };

    private RasmRhinoPart Framed(PartFrame frame) =>
        frame.Switch(
            this,
            model: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Model, frame = held.Plane, origin = pools.Lowered((Place)held.Plane.Origin) },
            sized: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Sized, frame = held.Plane, origin = pools.Lowered((Place)held.Plane.Origin) },
            facing: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Facing, frame = Plane.WorldXY, origin = pools.Lowered(held.Origin) },
            screen: static (pools, held) => new RasmRhinoPart {
                frame_kind = RasmRhinoFrameKind.Screen,
                frame = Plane.WorldXY,
                origin = pools.Lowered((Place)Point3d.Origin),
                projection = Indexed(held.Projection, pools.Crossed),
            });

    private RasmRhinoInput Lowered(PartInput input) =>
        input.Switch(
            this,
            passive: static (_, _) => new RasmRhinoInput { kind = RasmRhinoInputKind.Passive },
            press: static (_, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Press, edit = held.Run.Index },
            choose: static (_, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Choose, component = held.Of.First, choice = held.Value },
            hold: static (pools, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Hold, drag = pools.Drags.Add(pools.Lowered(held.Drag)) },
            enclose: static (pools, held) => new RasmRhinoInput {
                kind = RasmRhinoInputKind.Enclose,
                joins = pools.Joins.Add(held.Members, static member => new RasmRhinoJoin { when = new RasmRhinoScalar { constant = 1d }, component = member.Flag.First }),
                places = pools.Lowered(held.Members.Map(static member => member.At)),
            },
            carry: static (_, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Carry, edit = held.Drop.Index, onto = held.Onto });

    private static Option<Parameter> Held(PartInput input) =>
        input.Switch<Option<Parameter>>(
            passive: static _ => None,
            press: static _ => None,
            choose: static held => Some(held.Of),
            hold: static held => held.Drag.Motions.Last.Map(By),
            enclose: static _ => None,
            carry: static _ => None);

    private static Parameter By(Motion motion) =>
        motion.Switch(translate: static held => held.By, turn: static held => held.By, scale: static held => held.By, along: static held => held.By);

    private static RasmRhinoRange Run(Parameter parameter) => new() { first = parameter.First, count = (uint)parameter.Measure.Components.Count };

    private static RasmRhinoRange Indexed<T>(Option<T> held, Func<T, uint> first) => held.Map(value => new RasmRhinoRange { first = first(value), count = 1u }).IfNone(default(RasmRhinoRange));

    // --- [MOTIONS]

    private RasmRhinoMotion Lowered(Motion motion) =>
        motion.Switch(
            this,
            translate: static (_, held) => Moved(RasmRhinoMotionKind.Translate, held.By, held.Plane, held.Axes),
            turn: static (_, held) => Moved(RasmRhinoMotionKind.Turn, held.By, held.Plane, held.Axes),
            scale: static (_, held) => Moved(RasmRhinoMotionKind.Scale, held.By, held.Plane, held.Axes),
            along: static (pools, held) => new RasmRhinoMotion {
                kind = RasmRhinoMotionKind.Along,
                plane = Plane.WorldXY,
                components = Run(held.By),
                rail = pools.Lowered(held.Rail),
                turns = Convert.ToByte(held.Turns),
            })
        with { spans = Lowered(motion.Spans.Bind(static span => Seq(span.From, span.To))) };

    private static RasmRhinoMotion Moved(RasmRhinoMotionKind kind, Parameter by, Plane plane, Axes axes) =>
        new() { kind = kind, plane = plane, axes = axes.Mask, components = Run(by) };

    private uint Lowered(Rail rail) =>
        lowering.Rails.TryGetValue(rail, out uint at) ? at
        : lowering.Rails[rail] = Rails.Add(rail.Shape.Match(
                Left: curve => new RasmRhinoRail { geometry = Lowered(curve) },
                Right: path => new RasmRhinoRail { places = Lowered(path.Through), degree = path.Degree })
            with {
            from = Lowered(rail.From),
            to = Lowered(rail.To),
            flags = (rail.ByLength ? RasmRhinoRailFlagBits.ByLength : 0) | (rail.Scale == NumberScale.Logarithmic ? RasmRhinoRailFlagBits.Logarithmic : 0),
        });

    // --- [DRAGS]

    private RasmRhinoDrag Lowered(Drag drag) =>
        new() {
            constraint = drag.Constraint.Map(Lowered).IfNone(new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.None }),
            base_object = drag.BaseObject.Map(static held => new RasmRhinoObject { document = Optional(held.Document).Map(static document => document.RuntimeSerialNumber).IfNone(0u), id = held.ObjectId })
                .IfNone(default(RasmRhinoObject)),
            @base = Lowered(drag.Base.ToSeq()),
            distance = Lowered(drag.Distance.Map(static distance => (Scalar)distance).ToSeq()),
            motions = Motions.Add(drag.Motions, Lowered),
            limits = Lowered(drag.Limits.Bind(static limit => Seq(limit.Low, limit.High))),
            joins = Joins.Add(drag.Joins, join => new RasmRhinoJoin { when = Lowered(join.When), component = join.Of.First }),
            snaps = Lowered(drag.Snaps),
            snap_points = Lowered(drag.SnapPoints.Map(static at => (Place)at)),
            construction_points = Lowered(drag.ConstructionPoints.Map(static at => (Place)at)),
            previews = Objects.Add([.. drag.Previews]),
            pressure = Indexed(drag.Pressure, static held => held.First),
            elevator = drag.Permits.Elevator,
            flags = Permissions.Fold(default(RasmRhinoDragFlagBits), (flags, row) => row.Holds(drag.Permits) ? flags | row.Flag : flags)
                    | drag.Constraint.Map(static held => held is DragConstraint.OnConstructionPlane plane
                        ? (plane.ThroughBase ? RasmRhinoDragFlagBits.ThroughBase : 0) | (plane.ProjectsSnaps ? RasmRhinoDragFlagBits.ProjectsSnaps : 0)
                        : default).IfNone(default(RasmRhinoDragFlagBits)),
        };

    private RasmRhinoConstraint Lowered(DragConstraint constraint) =>
        constraint.Switch(
            this,
            onLine: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Line, data = new() { line = held.Line } },
            onArc: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Arc, data = new() { arc = held.Arc } },
            onCircle: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Circle, data = new() { circle = held.Circle } },
            onPlane: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Plane, data = new() { plane = held.Plane } },
            onSphere: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Sphere, data = new() { sphere = held.Sphere } },
            onCylinder: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Cylinder, data = new() { cylinder = held.Cylinder } },
            onGeometry: static (pools, held) => new RasmRhinoConstraint {
                kind = RasmRhinoConstraintKind.Geometry,
                data = new() { geometry = pools.Lowered(held.Geometry) },
                offset = held.Offset,
                wire_density = held.WireDensity,
                face = held.Face,
            },
            onConstructionPlane: static (_, _) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.ConstructionPlane },
            onTargetPlane: static (_, _) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.TargetPlane },
            onVirtualPlane: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.VirtualPlane, data = new() { plane = held.Plane } });

    // --- [PRIMITIVES]

    private RasmRhinoPrimitive Lowered(Primitive primitive, uint label, Unicolour on, Backdrop backdrop) =>
        primitive.Switch(
            (Pools: this, Label: label, On: on, Backdrop: backdrop),
            geometry: static (state, held) => state.Pools.Lowered(held.Value, owned: false, state.Pools.Lowered(held.Fill, state.Backdrop, state.On), held.Texture),
            built: static (state, held) => state.Pools.Lowered(state.Pools.lowering.Built[held], owned: true, default, None),
            sector: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Sector,
                fill = state.Pools.Lowered(held.Fill, state.Backdrop, state.On),
                data = new() {
                    sector = new() {
                        plane = held.Plane,
                        inner = state.Pools.Lowered(held.Inner),
                        outer = state.Pools.Lowered(held.Outer),
                        from = state.Pools.Lowered(held.From),
                        to = state.Pools.Lowered(held.To),
                        start_arrow = held.Start,
                        end_arrow = held.End,
                    },
                },
            },
            path: static (state, held) => held.Through is [var at]
                ? state.Pools.Point(at)
                : new RasmRhinoPrimitive {
                    kind = RasmRhinoPrimitiveKind.Path,
                    fill = state.Pools.Lowered(held.Fill, state.Backdrop, state.On),
                    data = new() {
                        path = new() {
                            places = state.Pools.Lowered(held.Through),
                            degree = held.Degree,
                            start_arrow = held.Start,
                            end_arrow = held.End,
                            flags = (held.Interpolated ? RasmRhinoPathFlagBits.Interpolated : 0) | (held.Closed ? RasmRhinoPathFlagBits.Closed : 0),
                        },
                    },
                },
            samples: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Path,
                data = new() {
                    path = new() {
                        samples = state.Pools.Lowered(held.Values.Map(static value => (Scalar)value)),
                        spans = state.Pools.Lowered(Seq(held.Across.From, held.Across.To, held.Along.From, held.Along.To)),
                        degree = 1,
                    },
                },
            },
            ruler: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Ruler,
                data = new() {
                    ruler = Faced(held.Facing) switch {
                        var faced => faced with {
                            drawn_from = state.Pools.Lowered(held.Drawn.Map(static drawn => drawn.From).IfNone(held.Rail.From)),
                            drawn_to = state.Pools.Lowered(held.Drawn.Map(static drawn => drawn.To).IfNone(held.Rail.To)),
                            graduations = state.Pools.Graduations.Add(held.Graduations, state.Pools.Lowered),
                            rail = state.Pools.Lowered(held.Rail),
                            label_style = state.Label,
                            spacing = held.Spacing,
                            major = held.Major,
                            medium = held.Medium,
                            minor = held.Minor,
                            flags = Markings.Fold(faced.flags | held.Side.Flags, (flags, row) => row.Holds(held) ? flags | row.Flag : flags),
                        },
                    },
                },
            },
            shape: static (_, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Shape,
                data = new() {
                    shape = new() {
                        unit = held.Unit,
                        sweep = held.Sweep.Map(static sweep => new RasmRhinoSweep {
                            horizontal = sweep.Horizontal,
                            vertical = sweep.Vertical,
                            latitudes = sweep.Latitudes,
                            longitudes = sweep.Longitudes,
                            latitude_highlight = sweep.LatitudeHighlight.IfNone(0),
                            longitude_highlight = sweep.LongitudeHighlight.IfNone(0),
                        }).IfNone(default(RasmRhinoSweep)),
                        kind = held.Form.Kind,
                        flags = held.Form.Flags,
                    },
                },
            },
            label: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Label,
                data = new() {
                    label = new() {
                        at = state.Pools.Lowered(held.At),
                        readings = state.Pools.Lowered(held.Reading),
                        along = state.Pools.Lowered(held.Along.Map(static along => new Place(along.X, along.Y, along.Z)).ToSeq()),
                        offset = held.Offset,
                        priority = held.Priority,
                        horizontal = held.Horizontal,
                        vertical = held.Vertical,
                    },
                },
            },
            image: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Image,
                data = new() {
                    image = held.Of.Switch(
                            state.Pools,
                            svg: static (pools, svg) => new RasmRhinoImage { svg = pools.Lowered(svg.Text) },
                            pixels: static (pools, pixels) => new RasmRhinoImage { image = pools.images[pixels] })
                        with { at = state.Pools.Lowered(held.At), size = held.Size },
                },
            },
            @object: static (_, held) => new RasmRhinoPrimitive { kind = RasmRhinoPrimitiveKind.Object, data = new() { @object = held.Id } });

    private RasmRhinoPrimitive Lowered(GeometryBase geometry, bool owned, RasmRhinoRange fill, Option<string> texture) {
        if (geometry is not Point point)
            return new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Geometry,
                fill = fill,
                data = new() { geometry = new() { geometry = Crossed(geometry, owned), texture = texture.Map(Lowered).IfNone(default(RasmRhinoRange)) } },
            };
        if (owned)
            retired.Add(point);
        return Point(point.Location);
    }

    private RasmRhinoPrimitive Point(Place at) => new() { kind = RasmRhinoPrimitiveKind.Point, data = new() { point = Lowered(at) } };

    private RasmRhinoRange Lowered(Option<Gradient> fill, Backdrop backdrop, Unicolour on) => Gradients.Add(fill.ToSeq(), gradient => this.Fill(gradient, backdrop, on).IfFail(error => {
        lowering.Faults.Add(error);
        return default;
    }));

    private RasmRhinoGraduation Lowered(Graduation graduation) =>
        new() { step = graduation.Step, marks = Lowered(graduation.Marks), divisions = (uint)graduation.Divisions, format = Lowered(graduation.Format, -1) };

    private static RasmRhinoRuler Faced(RulerFacing facing) =>
        facing.Switch(
            view: static _ => new RasmRhinoRuler { plane = Plane.WorldXY },
            normal: static _ => new RasmRhinoRuler { plane = Plane.WorldXY, flags = RasmRhinoRulerFlagBits.FacesNormal },
            @in: static held => new RasmRhinoRuler { plane = held.Plane, flags = RasmRhinoRulerFlagBits.FacesPlane });

    // --- [PANELS]

    private void Lowered(Panel panel, uint style, Seq<(uint Row, uint Caption)> styled, Seq<uint> rows) {
        uint at = Panels.Add(new RasmRhinoPanel {
            tracked = Lowered(panel.Placement.Tracked.ToSeq()),
            dismissed = Indexed(panel.Placement.Dismissed, static edit => edit.Index),
            style = rows[(int)style],
            width = panel.Width,
            inset_x = panel.Placement.Inset.Width,
            inset_y = panel.Placement.Inset.Height,
            horizontal = panel.Placement.Horizontal,
            vertical = panel.Placement.Vertical,
            flags = (panel.Placement.FillsWidth ? RasmRhinoPanelFlagBits.FillsWidth : 0) | (panel.Placement.AtPointer ? RasmRhinoPanelFlagBits.AtPointer : 0),
        });
        foreach (((PanelRow row, (uint Row, uint Caption) looked), int index) in panel.Rows.Zip(styled).Map(static (pair, index) => (pair, index))) {
            RasmRhinoCell shared = new() {
                shown = Lowered(row.Shown.IfNone(1d)),
                panel = at,
                row = (uint)index,
                style = rows[(int)looked.Row],
                extent = Extent(rows[(int)looked.Row]),
            };
            Cells.Add(shared with { kind = RasmRhinoCellKind.Row, caption = row.Caption.Map(Lowered).IfNone(default(RasmRhinoRange)), style = rows[(int)looked.Caption] });
            foreach ((PanelField field, int column) in row.Fields.Map(static (field, column) => (field, column)))
                Cells.Add(Lowered(field, shared with { column = (uint)column + 1u }));
        }
    }

    private RasmRhinoCell Lowered(PanelField field, RasmRhinoCell cell) =>
        field.Switch(
            (Pools: this, Cell: cell),
            drawn: static (state, _) => state.Pools.lowering.Drawn.Dequeue() switch {
                var (component, first, count) => state.Cell with {
                    kind = RasmRhinoCellKind.Drawn,
                    component = component,
                    parts = new RasmRhinoRange { first = (uint)first, count = (uint)count },
                },
            },
            entry: static (state, held) => state.Cell with {
                kind = RasmRhinoCellKind.Entry,
                text = state.Pools.Lowered(held.Text),
                placeholder = state.Pools.Lowered(held.Placeholder),
                edit = held.Commit.Index,
            },
            list: static (state, held) => state.Cell with { kind = RasmRhinoCellKind.List, component = held.Of.First });

    private float Extent(uint style) {
        RasmRhinoStyle row = lowering.Tables[(int)style].First;
        return (float)row.states[(int)RasmRhinoStyleState.Idle].extent.constant;
    }

    // --- [GEOMETRY]

    private uint Crossed(GeometryBase geometry, bool owned) =>
        Crossed(geometry, held => new Crossing(held, Interop.NativeGeometryConstPointer(geometry), owned ? None : Digest(geometry), owned));

    private uint Crossed(ViewportInfo viewport) => Crossed(viewport, held => new Crossing(held, Interop.NativeNonConstPointer(viewport), None, Owned: false));

    private uint Crossed(CommonObject held, Func<CommonObject, Crossing> crossing) {
        if (lowering.Crossed.TryGetValue(held, out uint at))
            return at;
        lowering.Crossings.Add(crossing(held));
        return lowering.Crossed[held] = (uint)lowering.Crossings.Count - 1u;
    }

    private static Option<uint> Digest(GeometryBase geometry) =>
        geometry is Curve or Surface or Brep or Mesh or SubD or Hatch or TextDot or NurbsCage or InstanceReferenceGeometry ? Some(geometry.DataCRC(0u)) : None;

    // --- [CROSSING]

    public bool Same(DisplayPools other) =>
        All.Zip(other.All).All(static pair => pair.First.Same(pair.Second))
        && Pool.Equal(header, other.header)
        && lowering.Crossings.Count == other.lowering.Crossings.Count
        && lowering.Crossings.Zip(other.lowering.Crossings).All(static pair => pair.First.Keeps(pair.Second));

    public RasmRhinoStatus Add(RasmRhinoSession* session, RasmRhinoDisplayCallbacks callbacks, RasmRhinoHandle* list) {
        nint handle = (nint)list;
        return Pinned(session, [], (native, rows) => NativeMethods.rasm_rhino_display_list_add(native, rows, callbacks, (RasmRhinoHandle*)handle));
    }

    public RasmRhinoStatus Define(RasmRhinoSession* session, RasmRhinoHandle list, DisplayPools prior) =>
        Same(prior) ? RasmRhinoStatus.Done : Pinned(session, prior.lowering.Crossings, (native, rows) => NativeMethods.rasm_rhino_display_list_define(native, list, rows));

    private RasmRhinoStatus Pinned(RasmRhinoSession* session, List<Crossing> kept, Entry<RasmRhinoDisplayList> entry) {
        using SpanOwner<nint> pointers = SpanOwner<nint>.Allocate(lowering.Crossings.Count);
        for (int at = 0; at < lowering.Crossings.Count; at++)
            pointers.Span[at] = at < kept.Count && lowering.Crossings[at].Keeps(kept[at]) ? 0 : lowering.Crossings[at].Pointer;
        fixed (RasmRhinoComponent* component = Components.Rows)
        fixed (double* value = Values.Rows)
        fixed (RasmRhinoOperation* operation = Operations.Rows)
        fixed (RasmRhinoScalar* scalar = Scalars.Rows)
        fixed (RasmRhinoPiece* piece = Pieces.Rows)
        fixed (RasmRhinoFormat* format = Formats.Rows)
        fixed (RasmRhinoGraduation* graduation = Graduations.Rows)
        fixed (RasmRhinoStop* stop = Stops.Rows)
        fixed (RasmRhinoGradient* gradient = Gradients.Rows)
        fixed (RasmRhinoStyle* style = Styles.Rows)
        fixed (RasmRhinoFont* font = Fonts.Rows)
        fixed (RasmRhinoReadingRun* reading = Readings.Rows)
        fixed (RasmRhinoRail* rail = Rails.Rows)
        fixed (RasmRhinoMotion* motion = Motions.Rows)
        fixed (RasmRhinoJoin* join = Joins.Rows)
        fixed (RasmRhinoDrag* drag = Drags.Rows)
        fixed (RasmRhinoPrimitive* primitive = Primitives.Rows)
        fixed (RasmRhinoPart* part = Parts.Rows)
        fixed (RasmRhinoCell* cell = Cells.Rows)
        fixed (RasmRhinoPanel* panel = Panels.Rows)
        fixed (RasmRhinoKeyEdit* key = Keys.Rows)
        fixed (Guid* id = Objects.Rows)
        fixed (RasmRhinoRange* text = Texts.Rows)
        fixed (char* character = Characters.Rows)
        fixed (nint* geometry = pointers.Span) {
            RasmRhinoDisplayList rows = header with {
                components = component,
                component_count = (nuint)Components.Rows.Length,
                values = value,
                value_count = (nuint)Values.Rows.Length,
                operations = operation,
                operation_count = (nuint)Operations.Rows.Length,
                scalars = scalar,
                scalar_count = (nuint)Scalars.Rows.Length,
                pieces = piece,
                piece_count = (nuint)Pieces.Rows.Length,
                formats = format,
                format_count = (nuint)Formats.Rows.Length,
                graduations = graduation,
                graduation_count = (nuint)Graduations.Rows.Length,
                stops = stop,
                stop_count = (nuint)Stops.Rows.Length,
                gradients = gradient,
                gradient_count = (nuint)Gradients.Rows.Length,
                styles = style,
                style_count = (nuint)Styles.Rows.Length,
                fonts = font,
                font_count = (nuint)Fonts.Rows.Length,
                readings = reading,
                reading_count = (nuint)Readings.Rows.Length,
                rails = rail,
                rail_count = (nuint)Rails.Rows.Length,
                motions = motion,
                motion_count = (nuint)Motions.Rows.Length,
                joins = join,
                join_count = (nuint)Joins.Rows.Length,
                drags = drag,
                drag_count = (nuint)Drags.Rows.Length,
                primitives = primitive,
                primitive_count = (nuint)Primitives.Rows.Length,
                parts = part,
                part_count = (nuint)Parts.Rows.Length,
                cells = cell,
                cell_count = (nuint)Cells.Rows.Length,
                panels = panel,
                panel_count = (nuint)Panels.Rows.Length,
                keys = key,
                key_count = (nuint)Keys.Rows.Length,
                objects = id,
                object_count = (nuint)Objects.Rows.Length,
                texts = text,
                text_count = (nuint)Texts.Rows.Length,
                characters = (ushort*)character,
                character_count = (nuint)Characters.Rows.Length,
                geometries = (void**)geometry,
                geometry_count = (nuint)lowering.Crossings.Count,
            };
            RasmRhinoStatus status = entry(session, &rows);
            GC.KeepAlive(lowering.Crossings);
            return status;
        }
    }

    // --- [LIFECYCLE]

    public Unit Clear() {
        foreach (Pool pool in All)
            pool.Clear();
        retired.AddRange(lowering.Crossings.Where(static crossing => crossing.Owned).Select(static crossing => crossing.Held));
        lowering = new();
        header = default;
        return unit;
    }

    public void Dispose() {
        foreach (Pool pool in All)
            pool.Dispose();
        foreach (CommonObject held in retired.Concat(lowering.Crossings.Where(static crossing => crossing.Owned).Select(static crossing => crossing.Held)))
            held.Dispose();
    }
}
