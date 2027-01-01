//! Help, aliases and shell completion share one public command index.
//! Only the command position is examined. Workload arguments stay intact.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Bytes = []const u8;
const eq = @import("options.zig").eq;

const Entry = struct {
    name: Bytes,
    usage: Bytes,
    description: Bytes,
    children: []const Entry = &.{},
    alias: ?Bytes = null,
};

fn cmd(name: Bytes, usage: Bytes, description: Bytes) Entry {
    return .{ .name = name, .usage = usage, .description = description };
}

fn alias(name: Bytes, target: Bytes) Entry {
    return .{ .name = name, .usage = "", .description = "Alias", .alias = target };
}

fn group(name: Bytes, description: Bytes, children: []const Entry) Entry {
    return .{ .name = name, .usage = if (eq(name, "compose")) "[-f FILE]... [--env-file FILE]... [--profile NAME]... [-p NAME] COMMAND" else "COMMAND", .description = description, .children = children };
}

const list = "[-q|--json] [--filter KEY=VALUE] [--sort FIELD]";
const commands = [_]Entry{
    cmd("run", "[OPTIONS] IMAGE [COMMAND [ARG...]]", "Create and start a container. Use --rootfs DIR COMMAND for a local root."),
    cmd("create", "[OPTIONS] IMAGE [COMMAND [ARG...]]", "Create a reusable definition without starting it."),
    cmd("start", "[-a|--attach] CONTAINER", "Start a saved definition and optionally wait in the foreground."),
    cmd("exec", "[-itd] [--privileged] [-e NAME=VALUE] [--env-file FILE] [-w DIR] [--user USER] CONTAINER COMMAND [ARG...]", "Execute a command in a running container."),
    cmd("attach", "CONTAINER", "Connect to the main session. Use Ctrl-P Ctrl-Q to detach."),
    cmd("ps", "[-a|--all] [-q|--json|--format FORMAT] [--filter KEY=VALUE] [--sort FIELD]", "List containers. Filter by id, name, image, label or status. Sort by these fields or created."),
    cmd("inspect", "[-f|--format FORMAT] [--type container|image] TARGET [TARGET...]", "Print a container definition and current state as JSON without environment values."),
    cmd("rename", "CONTAINER NAME", "Change the container name."),
    cmd("logs", "[-f] [--tail N] [--timestamps] [--since TIME] [--until TIME] [--stream STREAM] [--json] CONTAINER", "Read captured output. Times may be UTC, Unix timestamps or relative durations."),
    cmd("port", "CONTAINER [PORT[/PROTOCOL]|--json]", "Show published host addresses."),
    cmd("stats", "[--no-stream] [--json] CONTAINER", "Read resource usage and limits."),
    cmd("top", "[--json] CONTAINER", "List container processes."),
    cmd("pause", "CONTAINER", "Freeze the container using cgroups v2."),
    cmd("unpause", "CONTAINER", "Thaw a paused container."),
    cmd("restart", "CONTAINER", "Stop and start the same container."),
    cmd("stop", "[-t|--time SECONDS] CONTAINER", "Request shutdown, then kill after the timeout."),
    cmd("kill", "[-s|--signal SIGNAL] CONTAINER", "Send a signal to the main process. The default is KILL."),
    cmd("wait", "CONTAINER", "Wait for termination and print the exit code."),
    cmd("rm", "[-f|--force] [-v|--volumes] CONTAINER [CONTAINER...]", "Remove containers and their writable layers. -f stops running ones; -v removes anonymous volumes."),
    cmd("cp", "[-a] HOST_PATH CONTAINER:PATH", "Copy files into or out of a container. Reverse the paths to copy out."),
    cmd("diff", "[--json] CONTAINER", "Show changes in the writable layer."),
    cmd("commit", "[--format oci|docker] [--squash] [--rm] [--author NAME] CONTAINER [IMAGE]", "Create a local OCI or Docker snapshot."),
    cmd("mount", "[--timeout SECONDS] CONTAINER", "Print a temporary filesystem view."),
    cmd("unmount", "CONTAINER", "Release a filesystem view."),
    alias("umount", "unmount"),
    cmd("from", "[--name NAME] [--pull POLICY] [--platform PLATFORM] IMAGE|scratch", "Create a working container from an image or scratch."),
    cmd("export", "[-o TAR] CONTAINER", "Export the merged root filesystem."),
    cmd("pull", "[-q] [--json] [--platform linux/ARCH] [--policy FILE] IMAGE", "Download and verify an image. Print its pinned reference."),
    cmd("push", "[--format oci|docker] [--json] IMAGE", "Publish a local image or manifest list under its registry name."),
    cmd("copy", "[-a|--all] [--preserve-digests] [--format oci|docker|v2s2] [--platform P] [--sign-key KEY] [--sign-by GPG_KEY [--gpg-homedir DIR]] [--remove-signatures] [--policy FILE] SRC DEST", "Copy images between registries, OCI layouts, dir: and archives."),
    cmd("sync", "[-a|--all] [--scoped] [--preserve-digests] [--format oci|docker|v2s2] [--sign-key KEY] [--sign-by GPG_KEY [--gpg-homedir DIR]] [--remove-signatures] [--policy FILE] --src TYPE --dest TYPE SRC DEST", "Synchronize repositories or layouts without running containers."),
    cmd("list-tags", "[-q|--json] [docker://]REPOSITORY", "List remote repository tags without downloading manifests or layers."),
    cmd("images", list, "List images. Filter by name or digest. Sort by name, digest, layers or size."),
    cmd("rmi", "[-f|--force] IMAGE [IMAGE...]", "Remove one or more local image references."),
    cmd("tag", "IMAGE NEW_NAME", "Add a reference to a local image."),
    cmd("history", "[--json] IMAGE", "Display image history."),
    cmd("save", "[-o PATH] [--format oci|oci-dir|docker] IMAGE", "Save an image and its metadata."),
    cmd("load", "[-i PATH] [--name IMAGE] [--platform linux/ARCH]", "Load an OCI layout or image archive."),
    cmd("import", "TAR IMAGE", "Create an image from a root filesystem archive."),
    cmd("login", "-u USER --password-stdin [REGISTRY]", "Authenticate using a password read from standard input."),
    cmd("logout", "[REGISTRY]", "Remove saved registry credentials."),
    cmd("gc", "[--dry-run]", "Collect unreferenced layers and blobs."),
    cmd("build", "-t IMAGE [-f FILE] [--format oci|docker] [--platform PLATFORM] [--build-arg NAME[=VALUE]] [--secret SPEC] [--ssh SPEC] [--cache-from SPEC] [--cache-to SPEC] [--target STAGE] [--no-cache] [--pull[=POLICY]] [--network none|pasta] [-q] CONTEXT", "Build an OCI or Docker image from a local Containerfile or Dockerfile."),
    cmd("events", "[--container NAME] [--since TIME] [--until TIME] [--json]", "Read the local event history."),
    cmd("version", "[--json|--short]", "Show the release, target, Zig version and build mode."),
    cmd("info", "[--json] [-f|--format FORMAT]", "Show host capabilities, dependencies and storage paths."),
    group("container", "Manage container definitions and processes.", &.{
        alias("run", "run"),       alias("create", "create"),   alias("start", "start"),     alias("ls", "ps"),
        alias("exec", "exec"),     alias("attach", "attach"),   alias("inspect", "inspect"), alias("rename", "rename"),
        alias("logs", "logs"),     alias("port", "port"),       alias("stats", "stats"),     alias("top", "top"),
        alias("pause", "pause"),   alias("unpause", "unpause"), alias("restart", "restart"), alias("stop", "stop"),
        alias("kill", "kill"),     alias("wait", "wait"),       alias("rm", "rm"),           alias("cp", "cp"),
        alias("diff", "diff"),     alias("commit", "commit"),   alias("mount", "mount"),     alias("unmount", "unmount"),
        alias("export", "export"),
    }),
    group("image", "Manage local images, signing and registry transfers.", &.{
        alias("ls", "images"),                                                                                                                                                                                                                                                                       alias("rm", "rmi"),                                                                                                                                                   alias("pull", "pull"),                                                                                                                                                   alias("push", "push"),
        alias("tag", "tag"),                                                                                                                                                                                                                                                                         alias("history", "history"),                                                                                                                                          alias("save", "save"),                                                                                                                                                   alias("load", "load"),
        alias("import", "import"),                                                                                                                                                                                                                                                                   alias("build", "build"),                                                                                                                                              alias("prune", "gc"),                                                                                                                                                    alias("copy", "copy"),
        alias("sync", "sync"),                                                                                                                                                                                                                                                                       alias("list-tags", "list-tags"),                                                                                                                                      cmd("inspect", "[--remote] [--raw] [--config] [--platform P] [-f|--format FORMAT] IMAGE [IMAGE...]", "Inspect local or remote image metadata without layer downloads."), cmd("delete", "[--tag-only] [docker://]IMAGE", "Delete a remote manifest or tag."),
        cmd("referrers", "[--artifact-type TYPE] [--json] [docker://]IMAGE", "List OCI referrers for a remote manifest or index."),                                                                                                                                                                  cmd("attach", "--artifact-type TYPE [--annotation KEY=VALUE]... [docker://]IMAGE FILE[:MEDIA_TYPE]...", "Push an OCI artifact manifest referencing a remote image."), cmd("keygen", "--output-prefix PREFIX", "Generate an ECDSA P-256 sigstore key pair."),                                                                                   cmd("sign", "[--key KEY [--cert FILE [--cert-chain FILE]] | [--fulcio-url URL] [--oidc-token-file FILE | --oidc-token TOKEN] | --gpg-key ID [--gpg-homedir DIR]] [docker://]IMAGE", "Publish a sigstore, static X.509, keyless Fulcio or GPG signature attachment."),
        cmd("verify", "[--key PUB | (--cert-identity ID | --cert-identity-prefix PREFIX) --cert-oidc-issuer URL [--ca-roots FILE] [--cert FILE [--cert-chain FILE]] | --gpg-keyring FILE [--gpg-id ID]] [docker://]IMAGE", "Verify a remote sigstore, keyless Fulcio or GPG signature attachment."),
    }),
    group("volume", "Manage local, persistent volumes.", &.{
        cmd("create", "[NAME]", "Create a named or anonymous volume."),
        cmd("ls", list, "Filter by name or dangling=true|false. Sort by name or references."),
        cmd("inspect", "NAME", "Print volume ownership, references and location as JSON."),
        cmd("rm", "NAME", "Remove an unreferenced volume."),
        cmd("prune", "", "Delete volumes with no container references."),
    }),
    group("network", "Manage user-defined networks and aliases.", &.{
        cmd("create", "[--internal] [--ipv6[=true|false]] [-d|--driver bridge] [-o|--opt KEY=VAL] [--subnet CIDR] [--gateway IP] NAME", "Create a private dual-stack IPv4/IPv6 network."),
        cmd("ls", "[-q|--json|-f|--format FORMAT] [--filter KEY=VALUE]", "List named networks."),
        cmd("inspect", "[-f|--format FORMAT] NAME [NAME...]", "Show addresses and memberships as JSON."),
        cmd("connect", "[--alias NAME] NETWORK CONTAINER", "Join a network."),
        cmd("disconnect", "NETWORK CONTAINER", "Leave a network."),
        cmd("rm", "NAME", "Delete an unused network."),
        cmd("prune", "", "Delete all unused networks."),
    }),
    group("builder", "Manage scripted working-container builds and build cache entries.", &.{
        cmd("from", "[--name NAME] [--pull POLICY] [--platform PLATFORM] IMAGE|scratch", "Create a working container from an image or scratch."),
        cmd("copy", "[--chown UID[:GID]] [--chmod MODE] [--from IMAGE] CONTAINER SRC... DEST", "Copy local or image files into a stopped working container."),
        cmd("add", "[--chown UID[:GID]] [--chmod MODE] CONTAINER SRC... DEST", "Copy local files into a stopped working container."),
        cmd("run", "[--network none|pasta|host] [-u USER] [-w DIR] [-e K=V] CONTAINER [--] COMMAND [ARG...]", "Execute a build command inside a stopped working container."),
        cmd("config", "[OPTIONS] CONTAINER", "Update image configuration metadata on a stopped working container."),
        cmd("ls", "[--json]", "List cached build steps."),
        cmd("du", "[--json]", "Show per-step layer storage."),
        cmd("prune", "[-f|--force] [--json]", "Drop cached build steps and collect unreachable objects."),
    }),
    group("manifest", "Create, inspect and publish multi-platform manifest lists.", &.{
        cmd("create", "LIST [IMAGE...]", "Create a local multi-platform OCI image index."),
        cmd("add", "[--os OS] [--arch ARCH] [--variant VARIANT] LIST IMAGE", "Add or replace a platform manifest in a list."),
        cmd("remove", "LIST DIGEST", "Remove a member digest from a manifest list."),
        cmd("inspect", "[--remote] [--json] [docker://]LIST", "Print a local or remote manifest or index as JSON."),
        cmd("push", "[--format oci|docker] [--json] LIST [DESTINATION]", "Publish a manifest list and all member images to a registry."),
    }),
    group("healthcheck", "Check container health.", &.{
        cmd("run", "CONTAINER", "Run a configured probe. A failing probe returns 1."),
    }),
    group("system", "Inspect the local engine and clean up storage.", &.{
        cmd("info", "[--json] [-f|--format FORMAT]", "Show host capabilities, dependencies and storage paths."),
        cmd("df", "[--json]", "Measure space used in the engine directories."),
        cmd("prune", "[--dry-run|--volumes]", "Collect unreachable images and optionally unreferenced volumes."),
    }),
    group("generate", "Generate optional integration files.", &.{
        cmd("systemd", "CONTAINER", "Print a user unit for a persistent container."),
        cmd("systemd-socket", "[--socket PATH]", "Print paired systemd user socket and service units for the API."),
        cmd("docker-shim", "", "Print an executable wrapper script forwarding docker CLI calls to zctr."),
    }),
    group("api", "Serve an on-demand Docker Engine compatible HTTP API over a Unix socket.", &.{
        cmd("serve", "[--socket PATH] [--idle-timeout DURATION] [--once]", "Listen on a private Unix socket with SO_PEERCRED UID verification."),
    }),
    group("compose", "Manage a local multi-service project.", &.{
        cmd("up", "[-d|--detach] [--wait] [--wait-timeout SECONDS] [--build|--no-build] [--force-recreate] [--remove-orphans] [SERVICE...]", "Create or reuse services in dependency order."),
        cmd("down", "[-v|--volumes] [--remove-orphans]", "Remove project containers and networks. Add -v to remove unused project volumes."),
        cmd("start", "[SERVICE...]", "Start existing services and dependencies."),
        cmd("stop", "[SERVICE...]", "Stop services in reverse dependency order."),
        cmd("restart", "[SERVICE...]", "Restart existing service definitions."),
        cmd("ps", "[-q|--quiet|--json|--format=json] [SERVICE...]", "List project services."),
        cmd("logs", "[-f] [--tail N] [SERVICE...]", "Read project logs."),
        cmd("exec", "[-i] [-T|-t|-it] SERVICE COMMAND [ARG...]", "Execute a command in a running service."),
        cmd("build", "[--no-cache] [SERVICE...]", "Build project images locally."),
        cmd("pull", "[SERVICE...]", "Pull explicit service images."),
        cmd("watch", "[--no-up] [--quiet|-q] [--once] [SERVICE...]", "Watch develop.watch paths and sync, restart or rebuild services."),
        cmd("config", "[--services|--json|--format=json|-q|--quiet]", "Validate the project and show interpolated configuration."),
    }),
    group("config", "Inspect defaults for new containers.", &.{
        cmd("path", "", "Print the selected configuration file path."),
        cmd("show", "[--json]", "Validate defaults and show them with redacted environment values."),
    }),
    group("context", "Inspect CLI context metadata.", &.{
        cmd("inspect", "[-f|--format FORMAT] [NAME...]", "Print context metadata as JSON or Go template."),
    }),
    cmd("docker", "[ARG...]", "Run a command with Docker CLI compatibility translations."),
    cmd("podman", "[ARG...]", "Run a command with Podman CLI compatibility translations."),
    cmd("nerdctl", "[ARG...]", "Run a command with nerdctl CLI compatibility translations."),
    cmd("completion", "bash|zsh|fish", "Print a completion script for the selected shell."),
    cmd("help", "[COMMAND [SUBCOMMAND]]", "Show help without executing a command."),
};

const global =
    \\  --config FILE        Select run and create defaults
    \\  -q, --quiet          Suppress progress or print only identifiers in lists
    \\  --debug              Report command and elapsed time without arguments
    \\  --diagnostics=json   Emit a structured final error on stderr
    \\  --version            Show build information
    \\  -h, --help           Show help
    \\
;

const runtime =
    \\  -i, -t, -it                         Keep stdin open or allocate a terminal
    \\  -e NAME=VALUE, --env-file FILE      Set environment values
    \\  -l KEY[=VALUE], --label KEY[=VALUE] Attach metadata labels
    \\  -w DIR, --entrypoint CMD            Override working directory or entrypoint
    \\  --name NAME, --hostname NAME        Set the container name or hostname
    \\  --user USER[:GROUP], --group-add G  Set process identity and extra groups
    \\  --userns auto|single|private|keep-id
    \\  --pull missing|always|never
    \\  --network|--net pasta|none|host|NAME, --network-alias NAME
    \\  --add-host HOST:IP, --host-gateway
    \\  -p [ADDRESS:][HOST_PORT:]CONTAINER_PORT[/tcp|udp]
    \\  --privileged, --security-opt OPT    Run rootless system container (userns=private)
    \\  --cgroupns private|host, --init=false Configure cgroup namespace and init flag
    \\  --sysctl KEY=VALUE, --device PATH   Set namespaced sysctl or bind safe device
    \\  --read-only, --tmpfs PATH[:OPTIONS], --shm-size SIZE, --cap-add CAP, --cap-drop CAP
    \\  -v [HOST_PATH|VOLUME:]PATH[:ro], --mount type=bind|volume,src=SOURCE,dst=PATH[,ro]
    \\  --memory SIZE, --memory-swap SIZE, --cpus COUNT, --cpu-shares SHARES
    \\  --cpuset-cpus LIST, --cpuset-mems LIST, --pids-limit COUNT, --ulimit NAME=SOFT[:HARD]
    \\  --stop-signal SIGNAL, --stop-timeout SECONDS
    \\  --restart no|always|unless-stopped|on-failure[:N]
    \\  --health-cmd CMD, --health-interval TIME, --health-timeout TIME
    \\  --health-retries N, --health-start-period TIME, --health-start-interval TIME
    \\  --no-healthcheck, --log-driver local|none, --log-max-size SIZE, --log-max-files N
    \\
;

fn find(rows: []const Entry, name: Bytes) ?Entry {
    for (rows) |row| if (eq(name, row.name)) return row;
    return null;
}

pub fn public(name: Bytes) bool {
    return find(&commands, name) != null;
}

pub fn resolve(group_name: Bytes, name: Bytes) ?Bytes {
    const parent = find(&commands, group_name) orelse return null;
    const child = find(parent.children, name) orelse return null;
    return child.alias;
}

fn canonical(entry: Entry) Entry {
    return if (entry.alias) |target| find(&commands, target).? else entry;
}

pub fn requested(args: []const Bytes) ?[]const Bytes {
    if (args.len == 0) return null;
    if (eq(args[0], "help")) return if (args.len == 2 and eq(args[1], "--help")) args[0..1] else args[1..];
    if (eq(args[0], "--help") or eq(args[0], "-h")) return args[0..0];
    if (args.len < 2) return null;
    if (eq(args[1], "--help") or (args.len == 2 and eq(args[1], "-h"))) return args[0..1];
    const row = find(&commands, args[0]) orelse return null;
    if (row.children.len == 0 or args.len < 3) return null;
    if (eq(args[2], "--help") or (args.len == 3 and eq(args[2], "-h"))) return args[0..2];
    return null;
}

pub fn show(init: std.process.Init, path: []const Bytes, file: Io.File) !u8 {
    var data = Io.Writer.Allocating.init(init.arena.allocator());
    const w = &data.writer;
    var items: []const Entry = &commands;
    if (path.len == 0) {
        try w.writeAll("Usage: zctr [GLOBAL OPTIONS] COMMAND [ARG...]\n\nRun rootless Linux containers with crun.\n\nGlobal options:\n" ++ global);
    } else {
        if (path.len > 2) return error.UnknownCommand;
        const parent = find(items, path[0]) orelse return error.UnknownCommand;
        const entry = canonical(if (path.len == 1) parent else find(parent.children, path[1]) orelse return error.UnknownCommand);
        try w.print("Usage: zctr {s}", .{parent.name});
        if (path.len == 2) try w.print(" {s}", .{path[1]});
        if (entry.usage.len > 0) try w.print(" {s}", .{entry.usage});
        try w.print("\n\n{s}\n", .{entry.description});
        if ((path.len == 1 or eq(parent.name, "container")) and (eq(entry.name, "run") or eq(entry.name, "create"))) {
            try w.writeAll("\nOptions:\n");
            if (eq(entry.name, "run")) try w.writeAll("  -d, --detach, --rm                  Run in background or remove on exit\n");
            try w.writeAll(runtime);
        }
        items = entry.children;
    }
    if (items.len > 0) {
        try w.writeAll("\nCommands:\n");
        for (items) |item| try w.print("  {s:<13} {s}\n", .{ item.name, canonical(item).description });
        try w.writeAll("\nUse zctr help COMMAND for options.\n");
    }
    try file.writeStreamingAll(init.io, data.written());
    return 0;
}

fn choices(out: *Io.Writer, items: []const Entry) !void {
    for (items, 0..) |item, i| {
        if (i != 0) try out.writeByte(' ');
        try out.writeAll(item.name);
    }
}

pub fn completion(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len != 1) return error.Usage;
    const shell = std.meta.stringToEnum(enum { bash, zsh, fish }, args[0]) orelse return error.UnsupportedShell;
    var data = Io.Writer.Allocating.init(init.arena.allocator());
    const out = &data.writer;
    if (shell == .fish) {
        try out.writeAll("complete -c zctr -f\ncomplete -c zctr -n '__fish_use_subcommand' -l help -s h -d 'Show help'\n");
        for (commands) |entry| {
            try out.print("complete -c zctr -n '__fish_use_subcommand' -a '{s}' -d '{s}'\n", .{ entry.name, entry.description });
            if (entry.children.len != 0) {
                try out.print("complete -c zctr -n '__fish_seen_subcommand_from {s}' -a '", .{entry.name});
                try choices(out, entry.children);
                try out.writeAll("'\n");
            }
        }
        try out.writeAll("complete -c zctr -n '__fish_seen_subcommand_from completion' -a 'bash zsh fish'\n");
    } else {
        if (shell == .zsh) try out.writeAll("#compdef zctr\n");
        try out.writeAll("_zctr() {\n  local first choices\n");
        if (shell == .bash) {
            try out.writeAll("  first=${COMP_WORDS[1]}\n  if (( COMP_CWORD == 1 )); then first=''; fi\n");
        } else {
            try out.writeAll("  first=$words[2]\n  if (( CURRENT == 2 )); then first=''; fi\n");
        }
        try out.writeAll("  case \"$first\" in\n    ''|help) choices='");
        try choices(out, &commands);
        try out.writeAll(" --help --debug --quiet --config --diagnostics=json --version' ;;\n");
        for (commands) |entry| {
            if (entry.children.len == 0) continue;
            try out.print("    {s}) choices='", .{entry.name});
            try choices(out, entry.children);
            try out.writeAll("' ;;\n");
        }
        try out.writeAll("    completion) choices='bash zsh fish' ;;\n    *) choices='--help' ;;\n  esac\n");
        if (shell == .bash) {
            try out.writeAll("  mapfile -t COMPREPLY < <(compgen -W \"$choices\" -- \"${COMP_WORDS[COMP_CWORD]}\")\n}\ncomplete -o default -F _zctr zctr\n");
        } else {
            try out.writeAll("  compadd -- $=choices\n}\nif [[ $funcstack[1] == _zctr ]]; then _zctr \"$@\"; else compdef _zctr zctr; fi\n");
        }
    }
    try Io.File.stdout().writeStreamingAll(init.io, data.written());
    return 0;
}

test "group aliases refer to existing public commands" {
    for (commands) |parent| for (parent.children) |entry| {
        if (entry.alias) |name| try std.testing.expect(public(name));
    };
    try std.testing.expect(requested(&.{ "run", "alpine", "--help" }) == null);
    try std.testing.expect(requested(&.{ "container", "run", "alpine", "--help" }) == null);
    try std.testing.expectEqualStrings("ps", resolve("container", "ls").?);
}
