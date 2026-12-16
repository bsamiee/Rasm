using System.Net;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Rasm.Data.Remote;
using Rasm.Testing;

namespace Rasm.Data.Tests.Contracts;

public static class Wire {
    public static IO<Fixture<RemoteAddress>> Serve(Store target, RemoteCatalog catalog)
        => Listen(context => catalog.Handle(target, context.Request.BodyReader, context.Response.BodyWriter).RunAsync(context.RequestAborted).AsTask(), catalog);

    public static IO<Fixture<RemoteAddress>> Listen(RequestDelegate respond, RemoteCatalog catalog)
        => IO.liftVAsync(async env => {
            WebApplicationBuilder builder = WebApplication.CreateSlimBuilder();
            builder.WebHost.ConfigureKestrel(static options => options.Listen(IPAddress.Loopback, 0, static endpoint => endpoint.Protocols = HttpProtocols.Http2));
            WebApplication app = builder.Build();
            app.Run(respond);
            await app.StartAsync(env.Token).ConfigureAwait(false);
            RemoteAddress address = new(new Uri(app.Urls.Single()), catalog, Authenticate: Some<Func<HttpRequestMessage, IO<Unit>>>(static request => IO.lift(() => {
                request.VersionPolicy = HttpVersionPolicy.RequestVersionExact;
                return unit;
            })));
            return new Fixture<RemoteAddress>(address, _ => IO.liftVAsync(async _ => {
                await app.DisposeAsync().ConfigureAwait(false);
                return unit;
            }));
        });
}
