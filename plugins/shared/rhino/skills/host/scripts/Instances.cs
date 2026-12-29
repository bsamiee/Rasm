#!/usr/bin/env -S dotnet --
#:package Grasshopper2@9.3.26356.7001-rc
#:package LanguageExt.Core@5.0.0-beta-78
#:package ModelContextProtocol.Core@2.5.0
#:package RhinoCommon@9.3.26356.7001-rc
#:property ImportDirectoryBuildTargets=false
#:property LangVersion=preview
#:property ManagePackageVersionsCentrally=false
#:property PublishAot=false
#:property TargetFramework=net10.0

using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Grasshopper2.UI;
using LanguageExt;
using LanguageExt.Common;
using ModelContextProtocol;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Rhino;
using Rhino.PlugIns;
using static LanguageExt.Prelude;

namespace RhinoInstances;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Server(Uri Url);
internal sealed record Plugin(Dictionary<string, Server> McpServers);
internal sealed record Slot(string SlotId, int Port, int Pid, Uri Endpoint);
internal sealed record Slots(Slot[] Payload);
internal sealed record Output(string Stdout);

[JsonSourceGenerationOptions(JsonSerializerDefaults.Web, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(Plugin))]
[JsonSerializable(typeof(Slots))]
[JsonSerializable(typeof(Output))]
internal sealed partial class Wire : JsonSerializerContext;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Listing {
    public static void Print(IReadOnlyDictionary<int, string> slots)
        => Console.Write(string.Join('\n', [
            Line($"Rhino {RhinoApp.Version}", RhinoApp.IsPreRelease ? "pre-release" : null, string.Create(CultureInfo.InvariantCulture, $"Process ID {Environment.ProcessId}")),
            .. Section("Documents", RhinoDoc.OpenDocuments().Select(document => Line(
                Entry(document.Name, document.Modified),
                TryGetPortFor(host: null, document, out int port) && slots.TryGetValue(port, out string? slot) ? $"slot={slot}" : null,
                document.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber ? "active" : null))),
            .. PlugIn.GetPlugInInfo(PlugIn.IdFromName(nameof(Grasshopper2))) is { IsLoaded: true } ? Canvases() : [],
        ]));

    private static string Line(params IEnumerable<string?> facts) => string.Join(", ", facts.OfType<string>());

    private static string Entry(string? name, bool modified) => Line(string.IsNullOrEmpty(name) ? "untitled" : name, modified ? "modified" : "unmodified");

    private static IEnumerable<string> Section(string title, IEnumerable<string> entries) => [$"  {title}", .. entries.DefaultIfEmpty("none").Select(static entry => $"    {entry}")];

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static IEnumerable<string> Canvases()
        => Section(
            Line("Grasshopper 2 definitions", Editor.Instance is { Visible: true } ? "editor open" : null),
            Editor.Instance?.Documents.All.Select(static stack => Entry(Path.GetFileName(stack.Root.File.Path), stack.Root.Modified)) ?? []);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = nameof(TryGetPortFor))]
    private static extern bool TryGetPortFor([UnsafeAccessorType("Rhino.AI.RhinoAIHost, RhinoAI")] object? host, RhinoDoc document, out int port);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static class Program {
    public static async Task Main()
        => Console.WriteLine(await (Report | @catch(Unanswered, static error => IO.pure($"Rhino state unknown. {error.Message}")))
            .RunAsync(CancellationToken.None).ConfigureAwait(false));

    private static IO<string> Report
        => from text in IO.liftAsync(static env => File.ReadAllTextAsync(
               Path.Combine($"{AppContext.GetData("EntryPointFileDirectoryPath")}", "..", "..", "..", ".mcp.json"), env.Token))
           from plugin in Read(text, Wire.Default.Plugin)
           from slots in Call(plugin.McpServers["rhino-mcp-platform"].Url, "list_slots", [with(StringComparer.Ordinal)], Wire.Default.Slots)
           from applications in toSeq(slots.Payload.GroupBy(static slot => slot.Pid)).Traverse(Ask).As()
           select applications.IsEmpty ? "No Rhino serves a document" : string.Join('\n', applications);

    private static IO<string> Ask(IGrouping<int, Slot> application)
        => Call(application.First().Endpoint, "run_csharp", new(StringComparer.Ordinal) { ["script"] = Loader(application) }, Wire.Default.Output)
            .Map(static output => output.Stdout)
            | @catch(Unanswered, error => IO.pure(string.Create(CultureInfo.InvariantCulture, $"Process ID {application.Key} listing failed. {error.Message}")));

    private static IO<T> Call<T>(Uri endpoint, string tool, Dictionary<string, object?> arguments, JsonTypeInfo<T> answer)
        => from result in IO.liftVAsync(async env => {
            HttpClientTransport transport = new(new() { Endpoint = endpoint });
            await using (transport.ConfigureAwait(false)) {
                McpClient client = await McpClient.CreateAsync(transport, cancellationToken: env.Token).ConfigureAwait(false);
                await using (client.ConfigureAwait(false))
                    return await client.CallToolAsync(tool, arguments, cancellationToken: env.Token).ConfigureAwait(false);
            }
        })
           let text = string.Join('\n', result.Content.OfType<TextContentBlock>().Select(static block => block.Text))
           from decoded in result.IsError is true ? IO.fail<T>(text) : Read(text, answer)
           select decoded;

    private static IO<T> Read<T>(string json, JsonTypeInfo<T> type) => IO.lift(() => Optional(JsonSerializer.Deserialize(json, type)).ToFin(Error.New($"{type.Type.Name} JSON is null")));

    private static bool Unanswered(Error error) => (error.IsExpected && !error.Is(Errors.Cancelled)) || error.HasException<HttpRequestException>() || error.HasException<McpException>();

    private static string Loader(IEnumerable<Slot> slots)
        => string.Create(CultureInfo.InvariantCulture, $$"""
        var context = new System.Runtime.Loader.AssemblyLoadContext(null, isCollectible: true);
        try {
            context.LoadFromStream(new System.IO.MemoryStream(System.IO.File.ReadAllBytes({{JsonSerializer.Serialize(typeof(Listing).Assembly.Location)}})))
                .ManifestModule.ResolveMethod({{((Action<IReadOnlyDictionary<int, string>>)Listing.Print).Method.MetadataToken}})
                .Invoke(null, System.Reflection.{{nameof(BindingFlags)}}.{{nameof(BindingFlags.DoNotWrapExceptions)}},
                    null,
                    new object[] { new Dictionary<int, string> {
                        {{string.Join(", ", slots.Select(static slot => string.Create(CultureInfo.InvariantCulture, $"[{slot.Port}] = {JsonSerializer.Serialize(slot.SlotId)}")))}}
                    } },
                    null);
        } finally {
            context.Unload();
        }
        """);
}
