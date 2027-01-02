# [INFRASTRUCTURE]

Forge describes the machines and their services. The [cloud program](../infra/cloud-resources.ts) reads the standalone Forge flake selected by [the lock](../flake.lock) and manages the fleet and application resources in Pulumi Cloud. The [repository definitions](../infra/repositories.ts) hold every repository's settings, environments, variables and secret names.

## [01]-[CLOUD]

For the first apply, run `NAVGAN=1 nx deploy @rasm/infra` on the caller. This creates the Boat environments that routed commands need. The command creates or selects `bsamiee/rasm-infra/rasm`. Preview and destroy select existing stacks. Preview with `nx dry-run @rasm/infra`. Both preview and apply refresh provider state.

- First applies need the Pulumi organization, GitHub repository, Google project, and Cloudflare account, zone and Zero Trust organization
- First applies need the Tailscale account, Doppler projects, each owner's GitHub integration, 1Password vault and cache signing key
- Doppler config `deploy` supplies provider credentials, `PULUMI_ACCESS_TOKEN`, the provider's `DOPPLER_IAC_TOKEN` and `OP_SERVICE_ACCOUNT_TOKEN`
- Populate `deploy` from 1Password before the first apply
- Import existing provider objects under their declared resource names before managing them
- Associate each DNS address with its address-based resource name and each owner device with its node ID
- Tailnet DNS configuration belongs to the stack whole, global and split resolvers included
- After the initial apply, GitHub Actions uses environment `deploy`
- Google's trust condition binds the immutable repository ID, and service accounts bind individual environments
- 1Password holds each secret as item `<NAME>` with field `token`. Applies read every named item in one `op inject` call
- Applies write those values to Doppler configs and GitHub environment secrets, and Doppler syncs `release` to its GitHub environment
- Applies manage each repository's Boat environment, the shared builder environment, the telemetry endpoint and runner access
- Deploys typed on a machine with sandboxes run in their checkout's sandbox, which receives its caller's `DOPPLER_TOKEN` and `GOOGLE_CREDENTIALS`
- On a Forge machine, run `google <account> nx <target> @rasm/infra`, as that wrapper sets `GOOGLE_CREDENTIALS` to one account's sign-in
- Applies and previews list the vault's items once. Applies read a value when the version of its item changed, and the state keeps it until then
- To rotate a secret, edit its item and deploy. To add one, also add its name to the repository definitions
- `nx deploy <project>` selects production on the default branch, unpushed commits included, and preview elsewhere
- Workflow runs of that branch detached at their own commit select production too
- Nx passes the hosted configs and tracks their imports and package manifests
- Each `App.Binding.Webhook` supplies a production URL under its variable
- Workers read their signing values from the infrastructure stack under the same names
- `main` in `infra/package.json` names the module exporting `program`, which returns the name, variables and resources of a run's stack
- `--operation=destroy` removes a stack in place of applying it, `--exclude=<urn>` leaves a resource alone, and `--dryRun` previews either
- Cloud operations refresh provider state first. Pulumi Cloud keeps the history of every update

## [02]-[LOCAL_CONTAINERS]

`nx install @rasm/infra` uses Doppler config `dev`. Machines sharing one Docker engine share the Pulumi Cloud stack `local.<engine host>.<local domain>` and its per-app stacks. Supply Pulumi Cloud access in that config or the invoking session. An engine outside Forge's inventory takes a digest of its Docker engine ID in place of the host and keeps its state in `$XDG_STATE_HOME/pulumi`. Local buckets, lifecycle rules, credentials and bindings use the engine and workspace name, and preview retention still applies.

- Nx hands local Pulumi stacks back to the caller, including Linux callers. Pulumi uses the engine that Forge's `dockerHost` names, over SSH, or the machine's own. `DOCKER_HOST` overrides both
- App images build on that engine's own BuildKit, whatever builders a caller's machine lists, and pull base images as `dev`'s Docker Hub account
- T3 Code tunnels previews from the engine host's loopback
- Containers use the engine's default log driver
- Apps state CPU and memory as `limits` and shutdown time as `gracefulShutdownTimeout` in their hosting config
- Containers keep each SQLite, key-value, queue, workflow and Durable Object binding in one SQLite file on a volume of its own
- `Images` bindings and `notify` rules of a bucket need Cloudflare, so an app declaring either fails before its image builds
- Packages declaring a Docker client and .NET projects resolving `Testcontainers` hold `containers` in `metadata.channels`
- `containers` opens its channel to each suite and benchmark such a project runs
- Suites with the channel run on their engine's machine, where its socket, mapped ports and bind paths resolve
- Suites pull images with the registry configuration in the folder `DOCKER_CONFIG` names, and without credentials where the host exports none
- Pulumi places the development CA certificate in 1Password, and Forge installs it in the Mac system keychain
- Doppler `dev` carries the wildcard leaf and key, and Docker uploads both files and the TLS configuration to Traefik
- Authelia supplies `Remote-User` and `Remote-Email`, and Gotenberg answers at `https://gotenberg.rasm.localhost`
- Run `nx install <project>` to add an app to the same network
- `nx codegen @rasm/infra` generates the Doppler and 1Password providers. `nx upgrade @rasm/infra` updates provider and image pins

## [03]-[HOSTS]

[Forge](https://github.com/bsamiee/Parametric_Forge) owns installation, activation, enrollment and runtime credentials. Its typed listeners describe the address, port and transport. Public routes select a DNS owner. The HTTPS record at that host advertises its actual protocols and port. Atuin, Nx Cache, the niks3 API and OTLP ingest are public through Traefik, niks3 behind Cloudflare's proxy. niks3 clients upload archives to R2 with presigned URLs. Grafana and the telemetry stores use tailnet Services.

Each host runs an OpenTelemetry Collector on loopback, the one endpoint `OTEL_EXPORTER_OTLP_ENDPOINT` states to its programs. Collectors name their host, record `host.image.version` from running revision, queue on disk while Derby is out of reach, and filter metrics by semantic namespace. Derby's collector also receives OTLP at public route `otlp` without a credential, from Boat's export of sandbox and account figures and from machines that run no collector.

- `nix run .#install -- <host>` provisions a new identity, and connection errors on existing hosts stop the install
- Replacement with `--force-wipe` erases every disk of the host's row, Atuin records included, and no backup is made
- To recover Derby without its builder, check out the Forge revision containing its final SSH identities
- Run `nix eval --raw .#hydraJobs.x86_64-linux.recovery` there. The last part of the printed path names the recovery archive
- Fetch it with `gh run download --name <name> --dir <store>`, or join and extract the `<name>.zip.*` files of a Forge release
- Run `nix run .#install -- --force-wipe --from file:///absolute/path/to/store derby`. The store supplies disko and the system closure
- Apply the tailnet policy before enrollment
- Installers retire the previous node by ID before reboot, and empty the one-time enrollment key once the new machine is online
- `redeploy switch` activates the calling host, `redeploy switch <host>` selects one, and `redeploy switch --all` includes managed peers
- Compare the path each switch prints with `nix eval --json .#lib.deployment`
- Host telemetry records running revision in `host.image.version`, and an error during cleanup can follow a successful switch

### [03.1]-[LOCAL_MCP_SERVERS]

[Terminal plugin](../plugins/shared/terminal/.mcp.json) sends Atuin requests to [muxer](../products/ai/muxer/command.rs) on loopback. Path `/atuin/mcp` supplies program and argument. Clients sharing command, directory and environment share one process. [Relay](../products/ai/muxer/proxy/relay.rs) lets calls overlap. A server request for client input needs an unambiguous caller.

[Derang](../products/ai/derang/tools.rs) keeps the debugger sessions it can list and control in one process. Give each client its own stdio server in the checkout it debugs. Forge skips the automatic Tool plugin launch for Claude on servers. For a dedicated Claude debugging session there, run `claude --mcp-config '{"mcpServers":{"derang":{"command":"derang"}}}'` in the checkout.

## [04]-[CACHES]

- Public Nix reads use the Cloudflare domain on the existing `nix-cache` R2 bucket
- Only Derby's niks3 service needs the signing key and write credentials
- Derby's local PostgreSQL database tracks references for daily garbage collection with a 30-day retention period
- Forge enables niks3 automatic upload on NixOS and macOS
- CI pushes paths to the public niks3 route with GitHub OIDC tokens through `Mic92/niks3-action`, bound to the repository owner and `main`
- Hosts push with the niks3 API token that Pulumi generates in 1Password
- Nx tasks share one cache on Derby, which stores each file of every result once
- One cache server on Derby holds Nx results and `compiler-cache` files, and removes entries read longest ago once both outgrow free disk space
- Machines reach that cache at `nx-cache` directly, and GitHub runners at `nx-cache-ci` through Cloudflare, as some cannot connect to Derby's provider
- Cloudflare refuses entries above 100 MB, which `nx-cache` accepts
- Reads of the Nx cache take no token
- Writes take `NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN`, which Linux hosts and sandboxes hold, and Nx uploads nothing without it
- Compilers, clang-tidy and vcpkg share results at `compiler-cache`, behind every machine's own disk cache
- Macs keep sccache results on local disk. clang-tidy and vcpkg read the shared compiler cache without write access on a Mac
- Reads of `compiler-cache` take no token, and writes take the Nx cache token as `SCCACHE_WEBDAV_PASSWORD`
- Machines key compiles alike: Rust profiles set `trim-paths = "all"`, and Linux builders name Cargo's home `/usr/local/cargo`
- Compiling shells name Cargo's home, Rust toolchain and checkout root as sccache base directories, and Forge's sccache adds the build folder
- Repositories share Rust results with Rasm once their profiles, `rustflags` and Forge pin equal Rasm's, wherever each keeps its `build-dir`
- `--message-format short` leaves keys equal, and a compile that printed a warning in that form is not stored, so a hit always shows the full warning
- Boat sandboxes read these caches without a secret, the base builder included. Members write with the token their Boat environment holds
- Objects from the former writer need separate accounting because they predate the niks3 database. R2 aborts incomplete multipart uploads

## [05]-[GOOGLE_CLOUD]

Workload identity pool `github` in project `rasm-release` restricts GitHub OIDC by immutable repository ID. Service account bindings restrict impersonation to the `release` and `deploy` environments.

- `chrome-web-store` publishes Chrome Web Store releases from environment `release`
- `deploy` reconciles Google Cloud project and IAM resources from environment `deploy`
