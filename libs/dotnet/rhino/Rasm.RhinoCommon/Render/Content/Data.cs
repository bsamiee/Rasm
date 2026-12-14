using System.Runtime.Versioning;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Rasm.RhinoCommon.Persistence;
using Rhino.Render;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed record ContentData<T>(Guid Key, JsonTypeInfo<T> Format) where T : notnull {

    // --- [REGISTRATION]

    public IO<Unit> Register
        => IO.lift(static () => Session.PlugIn.Id).Bind(plugin => Native.Call<Unit>(Key, (_, _) => NativeMethods.rasm_rhino_content_data_register(plugin, Key)));

    // --- [PERSISTENCE]

    public unsafe IO<Option<T>> Read(RenderContent content)
        => (from plugin in IO.lift(static () => Session.PlugIn.Id)
            from text in use(static () => new StringHolder())
            from found in Native.Find<Unit>(Key, (_, _) => {
                rasm_rhino_status status = NativeMethods.rasm_rhino_content_data_read((void*)content.CppPointer, plugin, Key, (void*)text.NonConstPointer());
                GC.KeepAlive(content);
                return status;
            })
            from value in found.Traverse(_ => IO.lift(() => ArchivableDictionaries.Decoded(Format.Type.Name, () => JsonSerializer.Deserialize(text.ToStringSafe(), Format)))).As()
            select value).Bracket();

    public unsafe IO<Unit> Write(RenderContent content, T value)
        => from plugin in IO.lift(static () => Session.PlugIn.Id)
           from bytes in IO.lift(() => JsonSerializer.SerializeToUtf8Bytes(value, Format))
           from written in Native.Call<Unit>(Key, (_, _) => {
               fixed (byte* text = bytes) {
                   rasm_rhino_status status = NativeMethods.rasm_rhino_content_data_write((void*)content.CppPointer, plugin, Key, text, (nuint)bytes.Length);
                   GC.KeepAlive(content);
                   return status;
               }
           })
           select written;
}
