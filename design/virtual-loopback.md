---
issue: 315
slug: virtual-loopback
title: A loopback network per machine
status: proposed
created: 2026-11-24
authors: [progrium]
depends: []
areas: [kern, sandbox, cli, linux, web]
branch: []
---

# Proposal: A loopback network per machine

Nov 25, 2026 · Jeff Lindsay, <abbr title="AI-assisted work substantially directed by the named person, who takes responsibility for the result.">h.d.a.</abbr>

## Abstract

Give every machine its own loopback network. An `announce` or `bind` on 127.0.0.0/8 or `::1`, and a `connect` to one, stays inside the machine's kernel: devip joins the two conversations with in-kernel queues and never makes a host socket. Two machines can then listen on the same loopback port, a guest can't reach the host's loopback services by accident, and a loopback listen is allowed under `--net=outbound`, which is what build tools such as Mix need. A new `--net=loopback` gives a machine its loopback and nothing else, and `--net=disable` keeps masking `#I`. It becomes the default on every host and backend, and gives the web host a working loopback for the first time. The host's loopback is reached on purpose through a reserved address, `host.h9.internal` (169.254.0.1), opened port by port with `--net-host`. A guest server is published on a host port with `--publish`, which also remaps ports and ranges of them, and takes both the Plan 9 form the Linux VM draft's `publish` already uses and Docker's `-p` form. `--publish` also forwards Unix sockets, a host socket or a host port to a guest socket, and `--auto-publish` publishes each port the guest announces on the host's 127.0.0.1 as it announces it, up to a cap. `--net=enable` keeps its meaning for wildcard listens, which answer on the host and inside the machine.

## Background

### h9 today

A guest has no network stack of its own. drawterm's `#I` (`third_party/drawterm/kern/devip.c`) maps each conversation to a host socket through `so_socket`, `so_bind`, `so_connect`, and `so_listen`, and the Linux personality's sockets are devip conversations opened through `/net/tcp/clone` ([linux-net](epoch-0/linux-net.md); `socketCall`, `bindCall`, and `listenCall` in `src/linux/sys.zig`). So:

- **A guest listen is a host listen.** `announce tcp!127.0.0.1!8080` binds the host's 127.0.0.1:8080. A Linux `bind` to `0.0.0.0` becomes devip's `0.0.0.0!PORT`, and the host's wildcard.
- **Ports aren't remapped.** A guest server is on the host port it chose ([containers, section 11](../docs/containers.md#11-networking-and-published-ports)). Two machines, or a machine and a host process, that want the same port collide, and the second gets "address in use".
- **Loopback is the host's.** A guest's `connect` to 127.0.0.1 reaches whatever the host runs there: a dev database, an admin panel, another h9's `--serve` listener on 127.0.0.1:5640. [net-policy](epoch-0/net-policy.md) allowed this on purpose so `h9 mk` could test against a host dev server, and `--print` lists it as a caveat.
- **`--net=outbound` refuses every listen**, loopback included, because a loopback listen is a host listen. Programs that listen on loopback only to talk to themselves fail under the default profile. h9x runs its builds with `--net=enable` only because Mix listens on 127.0.0.1 for its build lock, which also lets the build listen on the host's wildcard.
- **`--net=disable` masks `#I`**, so a program in the tight profile can't use loopback at all, where Linux's `--network none` containers still have `lo`.
- **The web host has no network.** `src/kern/devip-wasm.c` has no sockets, and the policy masks `#I` there, so a guest in a page can't run a server and a client against each other.
- **Machines share devip.** devip's conversation tables are static, so every machine in a host process (an embedder's, or [child-machines](child-machines.md)' children) draws on the same 30 TCP and 10 UDP conversations, and they only stay apart because each conversation is a separate host socket.

Compose-style setups work around this with distinct ports on the host's 127.0.0.1 ([containers, section 15](../docs/containers.md#15-compose-several-machines)): the server runs with `--net=enable` and the client with `--net-allow 'tcp!127.0.0.1!PORT'`.

### Prior art

Linux network namespaces give each container its own `lo`, and that's what Docker and Podman containers see. Host loopback is then reached through a gateway address: Docker's `host.docker.internal`, or slirp4netns's 10.0.2.2, which rootless Podman leaves off unless it's asked for. Published ports (`-p HOST:CONTAINER`) are the way in. Users of those tools already expect a container's 127.0.0.1 to be its own.

Docker's `-p` takes `[HOSTADDR:][HOSTPORT:]CONTAINERPORT[/PROTO]`, with ranges such as `8000-8009:8000-8009`, and binds the host's wildcard unless an address is given; a bare `-p 80` publishes the container's 80 on a random host port. A container runtime that runs Linux containers on a user-space kernel in a host process, as h9 runs guests in its own, extends that form: `-p unix:HOST_SOCK:unix:GUEST_SOCK` forwards a host Unix socket to one in the guest, which is how it exposes `dockerd`'s socket without TCP 2375, and `-p HOSTPORT:unix:GUEST_SOCK` a host port to one. Its `--auto-publish` polls the guest's listeners every 200 ms and publishes each on the host's 127.0.0.1, up to 64, so a dev server started in a sandbox can be opened in a browser with no flags. Its static listeners are bound before its host sandbox locks down.

## Proposal

### The machine's loopback

Each machine has a loopback: a table of the ports its programs have announced on loopback addresses, and the conversations between them. It belongs to the machine, as the resolved-name table does ([net-policy](epoch-0/net-policy.md)), so two machines in one process never see each other's.

- **Loopback addresses** are 127.0.0.0/8 and `::1`, and their IPv4-mapped forms. A machine answers on every address in 127.0.0.0/8, as Linux's `lo` does.
- **An `announce` on a loopback address** registers the port in the machine's table, and makes no host socket. A port already announced there is "address in use" for that machine only. Port 0 takes a free port from the ephemeral range (32768 to 60999, Linux's default), so `getsockname` after `listen` reports it.
- **A `connect` to a loopback address** looks the port up in the table. If a conversation is announced there, devip makes a new conversation on the listener's side, joins the two with a pair of queues, and the listener's `listen` file returns it. If none is, the connect fails with "connection refused". The client's local address is the address it dialled, and its port comes from the ephemeral range.
- **Data** goes through kernel queues (`qio`), as devpipe's does: a TCP conversation is a byte stream with a hangup at each end, and a UDP one keeps datagram boundaries. A UDP `announce` on loopback receives the datagrams sent to its port, and a UDP send to a loopback port nobody has announced is dropped, as on Linux.
- **Status files** say what Linux and Plan 9 programs expect: `local` and `remote` give the loopback addresses and ports, and `status` the state.
- **Socket options** that have a meaning there are kept (`SO_RCVBUF` and `SO_SNDBUF` size the queues, `SO_REUSEADDR` is accepted), and the rest are accepted and ignored, as Linux does for TCP options on `lo`.
- **Readiness** comes from the queues' own wakeups (`h9_qwake`), as pipes' does, so `poll`, `select`, and edge-triggered `epoll` work on loopback sockets without the host-socket watcher.

Loopback conversations count against the machine's conversation limit like any other, and use no host descriptor.

### Wildcard listens

A wildcard announce (`*`, `0.0.0.0`, `::`, or a Linux `bind` to `INADDR_ANY`) means "every address the machine has", which now includes its loopback.

| `--net` | A wildcard announce | A loopback announce | Any other announce |
| --- | --- | --- | --- |
| `disable` | - (`#I` is masked) | - | - |
| `loopback` | Loopback only | Allowed | Refused |
| `outbound` | Loopback only | Allowed | Refused |
| `enable` | Loopback and the host's wildcard | Allowed | Allowed, on the host |

- **Under `outbound` and `loopback`**, a wildcard announce succeeds and registers on the loopback only. A Linux server that binds `0.0.0.0` by default then runs, answers clients in the same machine, and can be published with `--publish`.
- **Under `enable`**, it does both: it registers on the loopback and announces on the host's wildcard, as today. One conversation then gets calls from two places, and its `listen` file returns whichever comes first. If the host's port is taken, the announce fails, as today.
- **An announce on a specific non-loopback address** is a host announce, allowed only under `enable`, as today.

### Reaching the host's loopback

The host's loopback is reached through a reserved address, **`host.h9.internal`**, which is **169.254.0.1**.

- **`--net-host PORTS`** (repeatable) opens host loopback ports to the guest. PORTS is a dial string without a host, `tcp!5432`, `udp!53`, or `*!8000-8099`, or a bare port or range for TCP (`5432`, `8000-8099`). `--net-host '*'` opens every TCP and UDP port.
- **A `connect` to 169.254.0.1** on an opened port is made to the host's 127.0.0.1 on the same port, by h9, as a host socket. On a port that isn't opened, it's "permission denied", like any refused connect. Without `--net-host`, every port is refused.
- **devip's `cs` translates `host.h9.internal`** to 169.254.0.1 itself, without the host's resolver, and `localhost` to 127.0.0.1 and `::1`, so a lookup of either gives the same answer on every host, the web host included, and under any `--net-allow`.
- **Linux programs** use the address, or the name where the root's `/etc/hosts` lists it. When h9 supplies a Linux root's missing `/etc` files from `#Letc` ([abi-linux](../spec/abi-linux.md)), its `hosts` gains a `host.h9.internal` line beside `localhost`.
- **`--net-allow` patterns don't cover it.** A `connect` to 169.254.0.1 is decided by `--net-host` alone, so `--net-allow '*!*!*'` still doesn't open the host's loopback, and `--net-host` works with or without patterns.
- **The address is otherwise unreachable.** 169.254.0.0/24 is reserved by RFC 3927 and never configured on a link, so the alias can't hide a real host. The rest of link-local stays as net-policy left it.

`--net-host` reaches the host, so it's a usage error with `--net=disable` or `--net=loopback` (exit 2), as `--net-allow` is.

### Publishing a guest port

**`--publish SPEC`** (repeatable) makes h9 listen on the host and forward each connection into the machine. SPEC takes two forms, told apart by whether it contains a `!`.

The **Plan 9 form** is a host dial string followed by the guest's end:

| Form | Meaning |
| --- | --- |
| `tcp!HOSTADDR!HOSTPORT[!GUESTPORT]` | A host port to a guest port; GUESTPORT defaults to HOSTPORT |
| `tcp!HOSTADDR!HOSTPORT!unix!GUESTPATH` | A host port to a guest Unix socket |
| `unix!HOSTPATH!unix!GUESTPATH` | A host Unix socket to a guest Unix socket |
| `unix!HOSTPATH!GUESTPORT` | A host Unix socket to a guest port |

The **Docker form** is Docker's `-p`, extended for Unix sockets as that runtime's is:

| Form | Meaning |
| --- | --- |
| `[[HOSTADDR:]HOSTPORT:]GUESTPORT[/PROTO]` | A host port to a guest port; HOSTPORT defaults to GUESTPORT |
| `[HOSTADDR:]HOSTPORT:unix:GUESTPATH` | A host port to a guest Unix socket |
| `unix:HOSTPATH:unix:GUESTPATH` | A host Unix socket to a guest Unix socket |
| `unix:HOSTPATH:GUESTPORT` | A host Unix socket to a guest port |

- **The forms:** `--publish 8080` is `tcp!127.0.0.1!8080!8080` in both forms: it listens on the host's 127.0.0.1:8080 and forwards to the guest's 8080. `--publish 'tcp!127.0.0.1!9000!8080'` and `--publish 9000:8080` remap. `--publish 'tcp!*!8080'` and `--publish 0.0.0.0:8080:8080` listen on every host address, as Docker's `-p 8080:8080` does. An IPv6 host address is bracketed in the Docker form, `[::1]:9000:8080`, as Docker's is. HOSTADDR defaults to 127.0.0.1 in both forms, so a published port isn't on the local network unless asked.
- **Where the Docker form differs from Docker's:** its default host address is 127.0.0.1, not the wildcard, and a bare port publishes the same port on the host, not a random one, so the two forms agree on `--publish 8080`. An empty or zero HOSTPORT, Docker's way to ask for a random host port, is a usage error (exit 2). `/tcp` is accepted, and `/udp`, like the Plan 9 form's `udp!`, is a usage error until UDP is published (see Open issues).
- **Ranges.** A port in either form can be a range, `8000-8009`: `--publish 8000-8009` and `--publish 'tcp!127.0.0.1!9000-9009!8000-8009'` publish ten ports, each host port forwarding to the guest port at the same offset. A host range and a guest range must be the same length, or it's a usage error (exit 2), and a range can't go to a Unix socket. A range is one entry in `--print` and one `publish` plan line, but each port in it is listened on separately, and any one that can't be listened on fails the run with exit 125.
- **The same shape as the Linux VM draft's.** That draft publishes a VM port by writing `publish tcp!*!8080 80` to `/dev/linux/ctl`, and leaves a `--publish tcp!*!8080!80` flag as an open issue. The Plan 9 form is that flag, and the plan line is the ctl message's form: a host dial string, then the guest's end, `8080`, `8000-8009`, or `unix!/run/app.sock`.
- **h9 listens, not the guest.** The listener is h9's own, like `--serve`'s, outside the guest's policy, so publishing works under `outbound` and `loopback` and doesn't need `--net=enable`. Under `disable` there's no loopback to forward to, so it's exit 2. A host port that can't be listened on is exit 125, as `--serve`'s is.
- **Each host connection** to a guest port becomes a loopback connect to GUESTPORT, made by h9 for the machine. If nothing is announced there, h9 closes the host connection at once. A guest server that starts later gets the connections that arrive after it announces.
- **The guest sees the call come from `host.h9.internal`**, not from 127.0.0.1, so a server that trusts loopback peers doesn't trust the host's network by mistake.
- **UDP** isn't published in this proposal (see Open issues).

h9x's `--listen 8080` becomes `--publish 8080` on an `outbound` machine.

#### Unix sockets

A guest's Unix sockets aren't in devip. A named `AF_UNIX` socket is a pipe connected through `#s`, posted under the bound file's identity ([abi-linux](../spec/abi-linux.md)), so the loopback table doesn't hold Unix names, and a forward to one names a path in the guest.

- **A guest Unix socket** is GUESTPATH, resolved in the machine's namespace, the one its first process starts in. For each host connection, h9 connects to it as a Linux `connect` does: it posts its connection's pipe end and hands the post's name to the listener, for `accept` to open. If no listener has bound GUESTPATH, h9 closes the host connection at once, as for a port with no listener.
- **A host Unix socket** is a socket h9 binds at HOSTPATH and listens on, a stream socket with the host's umask, on every host, Windows 10's `AF_UNIX` included. A file already at HOSTPATH is exit 125, as a port in use is, so h9 never removes a file it didn't make. h9 removes its socket when the machine exits.
- **The guest sees the call come from an unnamed Unix peer** when the guest's end is a socket, as a Linux `accept` gives for a client that didn't bind, and from `host.h9.internal` when it's a port.
- **Unix forwards aren't auto-published**, and their host path isn't checked against `--dir` or `--bind`: like a published port, it's a decision by the person running the machine, and `--print` lists it.

```sh
# A Docker daemon in the guest, reached from the host without TCP:
h9 --root ./alpine --publish unix:$HOME/.h9/docker.sock:unix:/var/run/docker.sock dockerd &
DOCKER_HOST=unix://$HOME/.h9/docker.sock docker ps
```

#### Auto-publish

**`--auto-publish[=N]`** publishes each TCP port the guest announces on its loopback, or on the wildcard, on the host's 127.0.0.1 at the same port, so a dev server started in a sandbox can be opened in a browser with no `--publish`.

- **It follows the loopback table, without polling.** When an announce registers a TCP port in the machine's loopback table, the table tells h9, which listens on the host's 127.0.0.1 at that port through the `listen` handle and forwards as `--publish PORT` does. When the guest's last announce on that port closes, h9 closes its listener. The runtime above polls for listeners every 200 ms instead, because its listeners are in a network stack it doesn't hook; h9's are in a table it owns, so a published port is there as soon as the guest's `listen` returns, and a client the guest starts right after gets it.
- **127.0.0.1 only.** The host address is always 127.0.0.1, whatever address the guest announced on, so auto-publishing never opens a port on the local network. A port on another address needs `--publish`.
- **A cap.** At most N ports are auto-published at once, 64 if N isn't given. An announce past the cap is left unpublished, with a line on stderr, and is published if a slot frees while it's still announced. N is 1 to 1024; anything else is exit 2.
- **A port the host can't give is skipped.** If the host's 127.0.0.1 port is in use, or needs a privilege h9 doesn't have, h9 writes a line on stderr and leaves the guest's announce as it is: the guest's server still runs and still answers inside the machine. It's never exit 125, since the guest, not the person running it, chose the port.
- **`--publish` wins.** A guest port that an explicit `--publish` already forwards to isn't auto-published again, and doesn't count against the cap.
- **Each auto-published port is reported** with a line on h9's stderr, `h9: published tcp!127.0.0.1!5173 to 5173`, and one when it's withdrawn, so a script or a person can find the port without guessing.
- **Not on the web host**, which has no host listener, and not under `disable` (exit 2). Under `loopback`, `outbound`, and `enable` it's allowed: under `enable`, a wildcard announce already answers on the host's wildcard, so only loopback announces are auto-published.

### Several machines

- **Separate h9 processes** each have their own loopback. Two machines talk through the host: one publishes, the other opens that port with `--net-host` and dials `host.h9.internal`. That replaces `--net=enable` on the server and `--net-allow 'tcp!127.0.0.1!PORT'` on the client, and each machine can reach only the port it was given.

  ```sh
  h9 --dir ./images/greeter --ns /app/ns --publish 8080 --env port=8080 serve &
  h9 --net-host 8080 --rc 'hget http://host.h9.internal:8080/'
  ```

- **Machines in one process** (an embedder's) each get their own loopback. Two that should share one, as the containers in a Kubernetes pod share a network namespace, do it the Plan 9 way: one mounts the other's `/net` (below), and its dials and announces are then the other machine's. There's no shared loopback object, in keeping with [kernel-port](kernel-port.md)'s rule that two machines in a process share nothing unless one is handed a channel into the other.
- **A child machine's host is its parent.** Under [child-machines](child-machines.md), a child gets its own loopback, its `host.h9.internal` is its parent's loopback, and its `--publish` and `--auto-publish` listen on its parent's loopback. `#μ` takes `nethost`, `publish`, and `autopublish` lines like the CLI's flags. A child's `nethost` can't be broader than what reaches the parent, since it only reaches the parent's loopback, so nesting needs no new narrowing rule.
- **A mounted `/net` is the machine that serves it.** With `--serve-net`, an `.fd` mount ([fd-mounts](epoch-0/fd-mounts.md)), a served `MessagePort` ([port-streams](epoch-0/port-streams.md)), or anything else that imports a machine's `/net`, the importer's loopback dials and announces are that machine's, as importing a Plan 9 machine's `/net` gives you its network. The Linux layer already dials through whatever `/net` is mounted (`conv_remote` in `src/linux/sys.zig`).

### The web host

The web host binds `#I` with a loopback and nothing else, beside [websocket-9p](epoch-0/websocket-9p.md)'s `/net/ws`: every non-loopback announce and connect is refused, `cs` answers only `localhost`, `host.h9.internal`, and literal addresses, and `--net-host`, `--publish`, and `--auto-publish` are refused, since the page has no host sockets. A guest in a page can then run a server and its clients, such as a dev server and the tests against it, or, under the js-runtime draft, a Node server whose sockets are syscalls to h9. A page reaching a guest server is left to [port-streams](epoch-0/port-streams.md) (see Open issues).

### How it fits the other proposals

- **The Linux VM draft** gives the VM a slirp-style link whose gateway, 10.0.2.2, the netproxy Proc dials as 127.0.0.1 through devip. Under this proposal that dial reaches the machine's loopback, so the gateway stands for the machine, which is what h9's 127.0.0.1 now means, as a container's gateway does: a program in the VM reaches a 9front or Linux-personality server in the same machine at 10.0.2.2, and the host's loopback at `host.h9.internal` like any other program, under `--net-host`. Its `publish` ctl message announces through devip as before, so `publish tcp!127.0.0.1!8080 80` is a loopback announce that `outbound` allows, and `--publish` takes it the rest of the way to the host. Its test that `wget` reaches a server on the host's loopback through 10.0.2.2 gains `--net-host` and dials `host.h9.internal`.
- **[host-handles](host-handles.md)** gives the kernel a `dial` and a `listen` handle, and makes `--net disable` mean neither. The loopback needs no handle, since it never leaves the kernel, which is why it can exist under `loopback` and on the web host. `--publish`'s listeners, `--auto-publish`'s, and the `host.h9.internal` dials are made through the `listen` and `dial` handles, so a plan with neither opens nothing on the host. The `listen` handle allows the addresses the plan names, which for `--auto-publish` is any TCP port on the host's 127.0.0.1, at most N at a time, and for a Unix forward its HOSTPATH.
- **[kernel-port](kernel-port.md)** makes the kernel an instance with no globals. The loopback table is one of its tables, and devip's static conversation tables, which machines share today, become per-instance there too.
- **[file-interface](file-interface.md)** moves readiness to `ready` and `watch` on every channel, starting with queues and pipes. Loopback conversations are queues, so they get it with no work of their own. Until then, they use the `h9_qwake` path that pipes use.
- **[host-sandbox](host-sandbox.md)** binds h9's own listeners before it locks the process down, as the runtime above does. `--publish`'s ports and Unix sockets are bound then, with `--serve`'s. `--auto-publish` listens after lockdown, so a run with it keeps the right to bind TCP on 127.0.0.1 (Landlock's bind right by port can't cover ports the guest hasn't chosen yet, and Seatbelt's `network-bind` is limited to `localhost`).
- **[child-machines](child-machines.md)** and **[plan-format](plan-format.md)** gain `nethost`, `publish`, and `autopublish` lines, as above.
- **[net-policy](epoch-0/net-policy.md)** is refined, not replaced: its modes, patterns, link-local rule, and `cs` checks all stand, and they now describe the network outside the machine.

### The policy and the plan

- **`net.loopback`** joins the capability table: "loopback addresses are the machine's own; devip makes no host socket for them". `enforces:` lists it whenever `#I` is bound.
- **`--net=loopback`** is a new mode between `disable` and `outbound`: `#I` is bound, every non-loopback announce and connect is refused before a host socket is made, `cs` resolves only `localhost` and literal addresses, and `/net/ws` stays masked. `enforces:` lists it as `net.local`.
- **`--net=disable`** is unchanged: `#I` is masked, so the machine has no loopback either, and devip can't be reached at all. The tight profile's default stays `disable`.
- **The order** for narrowing ([child-machines](child-machines.md), [plan-format](plan-format.md)) is `disable` < `loopback` < `outbound` < `enable`.
- **`--net-allow` patterns** describe the network outside the machine. A connect to the machine's loopback is never checked against them. A pattern whose whole address range is loopback, such as `tcp!127.0.0.1!8080`, would match nothing, so it's a usage error (exit 2) whose message names `--net-host` and `--publish`.
- **Plan lines** ([plan-format](plan-format.md)): `nethost tcp!5432`, `publish tcp!127.0.0.1!9000 8080`, `publish tcp!127.0.0.1!8000-8009 8000-8009`, `publish unix!/home/me/.h9/docker.sock unix!/var/run/docker.sock`, and `autopublish 64`. A `--publish` in the Docker form is written to the plan in this form. All of them widen, so a flag after `--plan` can drop one but not add one, and a lower `autopublish` cap narrows.
- **`--print`** prints `net-host:` and `publish:` sections after `net-allow:`, with `auto-publish: N` when it's on. The caveat "outbound connections can reach any address the host can except link-local, including its loopback and local network" loses "its loopback". New ones:

| Setup | Caveat |
| --- | --- |
| `--net-host` | "the guest can reach the host's loopback on PORTS, through host.h9.internal" |
| `--publish` on a non-loopback host address | "published port PORT is reachable by anything that can reach the host on ADDR" |
| `--publish` from a host Unix socket | "the guest's GUEST is reachable by any host process that can open HOSTPATH" |
| `--auto-publish` | "any port the guest listens on is published on the host's 127.0.0.1, up to N, where any host process can reach it" |
| `enable` | "servers in the guest that listen on * are reachable by anything that can reach the host's ports; ones on 127.0.0.1 only from inside the machine" |

### CLI and API

| Flag | Meaning |
| --- | --- |
| `--net-host PORTS` (repeatable) | Opens host loopback ports to the guest, at `host.h9.internal` (169.254.0.1) |
| `--publish SPEC` (repeatable) | h9 listens on a host port, range, or Unix socket and forwards to the guest's loopback port or Unix socket; SPEC is the Plan 9 form (`tcp!HOSTADDR!HOSTPORT[!GUESTPORT]`) or the Docker form (`[[HOSTADDR:]HOSTPORT:]GUESTPORT`), each with ranges and `unix` ends |
| `--auto-publish[=N]` | Publishes each TCP port the guest announces on the host's 127.0.0.1, at most N (64) at once |

`Policy` gains `net_host`, and `Machine.Options` gains `publish` and `auto_publish`. A `publish` entry is parsed once, into a host end (a TCP address and port range, or a Unix path) and a guest end (a port range or a Unix path), and the CLI's two forms and the plan line all produce it.

## Rationale

**Loopback in the kernel, not the host.** The alternatives were per-machine host network namespaces (Linux only, needs privileges or user namespaces, and nothing like it on macOS, Windows, or the web host), or rewriting loopback addresses to host ports (h9 would still hold a host port per guest listen, and two machines would still compete for the host's port space). A table and queues in devip behave the same on every host and backend, need no privilege, and cost no host descriptor.

**Queues, not host socketpairs.** A loopback connection could be a host `socketpair`, which would let devip's existing `sfd` paths, the host-socket watcher, and `h9so_recvfrom`'s `MSG_PEEK` work unchanged. It was rejected because the web host has no sockets, Windows has no `socketpair` for `AF_UNIX`, every loopback connection would cost two host descriptors, and the `local` and `remote` files would still need h9's addresses. Queues are what pipes already use, with readiness already wired for them.

**Default, not opt-in.** It fixes the collisions for everyone, lets `outbound` run programs that listen on loopback (Mix, test suites that start a server, an in-guest database), and closes the host's loopback services to guests that didn't ask for them, h9's own `--serve` listener among them. The cost is that a guest can no longer reach a host dev server at 127.0.0.1 without saying so. net-policy allowed that to keep `h9 mk` against a host server working, and `--net-host` now keeps it working with one flag, scoped to the ports it needs. Docker and Podman users already expect a container's 127.0.0.1 to be its own.

**A reserved address, not falling through to the host.** A connect to the guest's 127.0.0.1 on a port nobody in the guest announced could go to the host instead, so existing configs that say `localhost:5432` keep working. It was rejected because where a connection goes would depend on timing: a client that tries before its in-guest server announces would reach the host's server on the same port. A separate address makes the destination part of what the guest dialled.

**169.254.0.1, not a private or loopback address.** An address in 10.0.0.0/8 or 192.168.0.0/16, as slirp4netns and Docker Desktop use, could shadow a real host on the user's network. Carving one out of 127.0.0.0/8 would break programs that bind other loopback addresses. 169.254.0.0/24 is reserved and never assigned, so the alias shadows nothing, and link-local is already special to h9's policy.

**`--net-host` beside `--net-allow`, not inside it.** Under `--net-allow` the patterns are the whole policy, so opening one host port through a pattern would close the rest of the network. A pattern like `*!*!*` would also open the host's loopback by accident. Keeping the host's loopback under its own flag means each flag means one thing.

**No `--loopback host` to keep today's behaviour.** A switch that gives the guest the host's loopback again would bring back the collisions and the open host services for every port, to save one flag. `--net-host '*'` and `--publish` cover what it would, with each direction said separately.

**Publishing by h9, not by `--net=enable`.** Publishing a port is a decision by the person running the machine, so the listener is h9's, as `--serve`'s is. The guest only listens on its own loopback, and `--net=enable` stays the one way a guest can open host ports itself.

**Both forms, not one.** The Plan 9 form is the dial string h9 uses everywhere else (`--serve`, `--net-allow`, `--net-host`, the plan line, and the Linux VM draft's ctl message), so a `publish` line reads like the flag. The Docker form is what people coming from Docker and Podman type without thinking. They can't be confused, since a dial string always has a `!` and Docker's form never does, and both parse to one entry, so nothing downstream knows which was given. The Docker form keeps h9's defaults, 127.0.0.1 and the same port, rather than Docker's, since a guest port on the local network or on a random port by accident is worse than a difference from Docker that `--print` shows.

**Unix forwards to a guest path, not Unix names in the loopback table.** The table could hold Unix names beside ports, so a forward looked a name up as a port forward does. It was rejected because a guest's Unix sockets already have a home, `#s` posts under the bound file's identity, which Linux programs in the machine connect through. A second table would split them: a socket bound by one program wouldn't be in the table, or would be in both. Connecting to the path as a Linux client does reaches exactly what the guest's own clients reach.

**Auto-publish from the table, not by polling.** The runtime in Background polls every 200 ms because its listeners live in a network stack it would have to hook. h9's loopback table is h9's, and an announce is already a call into it, so telling h9 there costs nothing when nobody announces, and a port is published before the guest's `listen` returns instead of up to 200 ms later, which matters for a test that starts a server and opens it from the host right away.

**Auto-publish on 127.0.0.1 only, with a cap.** It's a way to open a dev server in a browser, not to serve a network, so the host address isn't the guest's to choose. The cap bounds how many host ports and descriptors a guest that listens in a loop can take; 64 is what that runtime uses, and covers a dev server, its HMR socket, and a handful of services. A port the host can't give is skipped, not fatal, since the guest chose it.

**Published calls from `host.h9.internal`, not 127.0.0.1.** Servers often trust loopback peers, for an admin port or an unauthenticated debug endpoint. Calls that came from outside the machine shouldn't get that trust, and Docker's published ports likewise arrive from the bridge's gateway, not from the container's loopback.

**A `loopback` mode, not loopback under `disable`.** Giving `disable` a loopback would let the tight profile run programs that only talk to themselves, but masking `#I` is a stronger guarantee than a refusal in devip, and some runs want devip out of reach entirely. Renaming today's `disable` to `none` and giving `disable` the loopback would change what every existing `--net=disable` means. A new mode keeps `disable` as it is and makes the loopback-only machine one word away.

## Compatibility

- **Guests that reach host loopback services** stop reaching them: a connect to 127.0.0.1 on a port nothing in the guest announced is "connection refused". They need `--net-host PORT` and `host.h9.internal`.
- **Host clients of guest servers on 127.0.0.1** stop reaching them, even under `--net=enable`. They need `--publish`. Servers on `*` under `--net=enable` are reachable from the host as before.
- **`--net=outbound`** now allows loopback and wildcard announces, on the machine's loopback only. Scripts that used `--net=enable` only for that, as h9x's builds do, can drop it.
- **`--net=disable`** is unchanged. **`--net=loopback`** is new, and `#μ` and plan `net` lines take it.
- **`--net-allow` with a loopback-only pattern** is exit 2, naming `--net-host`. net-policy's case `a name pattern allows a connect through cs` used `tcp!localhost!PORT` against a host listener; it moves to a non-loopback address.
- **`cs`** answers `localhost` and `host.h9.internal` itself.
- **h9's own tests** dial listeners the test opens on the host's 127.0.0.1 (net-policy's and the backend tests' `expectNet` cases, and `tests/dotlserver.zig`), and 9p-roots' cases serve from a second h9 on `tcp!127.0.0.1!PORT`. They move to `--net-host` and `host.h9.internal`, or to `--publish`, in the same change.
- **New flags** `--net-host`, `--publish`, and `--auto-publish`, new plan lines `nethost`, `publish`, and `autopublish`, and new `Machine.Options` and `Policy` fields. Nothing existing changes meaning except as above.
- **`--print`:** `net.loopback` in `enforces:`, two new sections, `auto-publish:`, and the caveats above.
- **Docs:** [containers](../docs/containers.md) sections 11 and 15 and the manual's networking chapter change their recipes to `--publish` and `--net-host`.
- **Vendored tree:** `devip.c` gains the loopback branches at `announce`, `connect`, the `listen` open, and its read, write, and close paths, as calls into h9's own `src/kern/loopback.c`. `scripts/vendor-drawterm.sh` merges them across upstream updates.

## Security

- **What the guest can no longer reach by default:** every service on the host's loopback, including databases, admin interfaces, and other h9 machines' `--serve` listeners. Under `--net-host` it reaches only the ports named.
- **What the guest newly can:** listen on its own loopback under `outbound` and `loopback`. That reaches nothing outside the machine: the only ways in are `--publish`, which the person running it chose, and `--net=enable`, as before.
- **Published ports** listen on the host's loopback unless an address is given, so publishing doesn't open the local network by accident, and `--print` lists a non-loopback one as a caveat. Calls arrive from `host.h9.internal`, so they don't get the trust a guest server gives loopback peers.
- **Unix forwards** reach the guest socket at GUESTPATH and nothing else, through the same `#s` connect a guest client makes. A host socket h9 binds is open to any host process the host's permissions on HOSTPATH let in, which is why its directory is the person's choice and `--print` lists it. h9 won't replace an existing file at HOSTPATH, so a forward can't be used to clobber one.
- **Auto-publish lets the guest open host ports**, which nothing else does without `--net=enable`: any TCP port on the host's 127.0.0.1, up to the cap. That reaches no other host, and calls come from `host.h9.internal`. What the guest gains is the ability to take a free port on the host's loopback before a host service does, so a guest could squat on a port the host expects; it's opt-in for that reason, and each port is reported on stderr. The listeners count against the cap and are closed when the guest stops announcing.
- **Isolation between machines in one process** rests on the per-machine table. A machine reaches another's loopback only through that machine's `/net`, mounted on purpose. Tests cover two machines on one port in one process.
- **The alias** is checked before the policy's link-local rule and decided only by `--net-host`, so `--net-allow` patterns can't open it, and it can't be used to reach other link-local addresses: h9 rewrites only 169.254.0.1, and only to the host's 127.0.0.1.
- **`loopback`** runs devip code with no way out: every path to a host socket goes through the same check, before the socket exists, and a test shows a host listener sees nothing. Those who want devip unreachable use `disable`, which masks it as before.

## Done criteria

Integration cases tagged `[virtual-loopback]`, using rc's writes to `/net` ctl files and Linux programs from the Alpine fixture:

- [ ] `test "two machines listen on the same loopback port [virtual-loopback]"`: two h9 processes each run `aux/listen1 -t tcp!127.0.0.1!PORT` while the test holds the host's 127.0.0.1:PORT, and each answers its own client.
- [ ] `test "outbound allows a loopback listen [virtual-loopback]"`: `listen1` on `tcp!127.0.0.1!PORT` and a client in the same machine, under the default profile.
- [ ] `test "a wildcard listen under outbound is loopback only [virtual-loopback]"`: a Linux server on `0.0.0.0` answers a Linux client on 127.0.0.1, and the host can't connect.
- [ ] `test "a guest loopback listener isn't reachable from the host [virtual-loopback]"`, under `--net=enable`.
- [ ] `test "a wildcard listen under enable answers the host and the guest [virtual-loopback]"`
- [ ] `test "a guest can't reach the host's loopback by default [virtual-loopback]"`: a connect to the test's listener on 127.0.0.1 is refused, and to 169.254.0.1 is "permission denied", and the listener sees nothing.
- [ ] `test "--net-host opens one host port through host.h9.internal [virtual-loopback]"`, and another port stays refused.
- [ ] `test "--net-allow doesn't open host.h9.internal [virtual-loopback]"`: under `--net-allow '*!*!*'`.
- [ ] `test "--publish forwards a host port to a guest port [virtual-loopback]"`, with `tcp!127.0.0.1!9000!8080`, and the guest's `remote` is 169.254.0.1.
- [ ] `test "a published port with no guest listener closes [virtual-loopback]"`
- [ ] `test "--publish takes the Docker form [virtual-loopback]"`: `9000:8080` and `127.0.0.1:9000:8080/tcp` forward as `tcp!127.0.0.1!9000!8080` does, and `--print` shows the same `publish` line for both.
- [ ] `test "--publish forwards a port range [virtual-loopback]"`: `9000-9002:8000-8002` reaches three guest servers at their offsets, and mismatched ranges are exit 2.
- [ ] `test "--publish with /udp or udp! is a usage error [virtual-loopback]"`
- [ ] `test "--publish forwards a host Unix socket to a guest Unix socket [virtual-loopback]"`: a Linux server on `/run/app.sock` answers a host client on the host socket, and the socket is gone after exit.
- [ ] `test "--publish forwards a host port to a guest Unix socket [virtual-loopback]"`
- [ ] `test "--publish refuses an existing host socket path [virtual-loopback]"`: exit 125, and the file is untouched.
- [ ] `test "--auto-publish publishes a guest listener as it announces [virtual-loopback]"`: a host client connects as soon as the guest's server prints that it's listening, the stderr line names the port, and the host listener closes after the guest's does.
- [ ] `test "--auto-publish stops at its cap [virtual-loopback]"`: with `--auto-publish=2`, a third listener isn't published until one of the first two closes.
- [ ] `test "--auto-publish skips a host port in use [virtual-loopback]"`: the test holds the host's port, the run continues, and the guest's server answers inside the machine.
- [ ] `test "--net=loopback gives loopback and nothing else [virtual-loopback]"`: a loopback server and client work, and a connect to the test's host listener is refused.
- [ ] `test "--net=disable still masks #I [virtual-loopback]"`
- [ ] `test "UDP on loopback keeps datagrams [virtual-loopback]"`
- [ ] `test "epoll on loopback sockets [virtual-loopback]"`: an edge-triggered server and client in Linux.
- [ ] `test "cs translates localhost and host.h9.internal [virtual-loopback]"`
- [ ] `test "a loopback-only --net-allow pattern is a usage error [virtual-loopback]"`
- [ ] `test "--print shows net-host, publish, auto-publish, and net.loopback [virtual-loopback]"`
- [ ] `test "two machines in one process don't share loopback [virtual-loopback]"`: a unit or backend test on `Machine`.
- [ ] Web: `await test('a loopback server and client on the web host [virtual-loopback]', ...)` in `tests/web/`.
- [ ] Demo: an Elixir project from h9x's examples builds with `--net=outbound`.

## Implementation

1. `src/kern/loopback.c`: the per-machine port table, conversation pairs over `qio` queues, ephemeral ports, and readiness through `h9_qwake`. Unit tests for the table.
2. The branches in `devip.c`: loopback `announce`, `connect`, the `listen` open (with both sources for a wildcard under `enable`), read, write, close, and the status files. `cs` answers `localhost` and `host.h9.internal`.
3. `src/kern/linuxnet.c` and `src/linux/sys.zig`: readiness, `shutdown`, `SO_ERROR`, `recvfrom` and `sendto` with `MSG_PEEK` on loopback conversations, and `bindCall`'s wildcard handling.
4. The policy: `net.loopback`, the `loopback` mode, loopback under `outbound`, `net_host` and the 169.254.0.1 rewrite, the loopback-pattern usage error, `--print`, and the caveats.
5. `--publish`: the two forms' parser into one entry, ranges, h9's host listeners and the forwarding, with exit 125 on a port that can't be listened on.
6. Unix forwards: h9's host Unix listeners, and the connect to a guest socket path through `#s`, shared with the Linux layer's `connect`.
7. `--auto-publish`: the loopback table's announce and close hooks, the cap, and the stderr lines.
8. The web host: `#I` bound with loopback only.
9. `#Letc`'s `hosts` line, and `nethost`, `publish`, and `autopublish` for `#μ` if [child-machines](child-machines.md) is in by then.
10. Existing tests that dial the host's loopback move to `--net-host` or `--publish`. The integration and web cases, then docs: MANUAL.md's networking chapter, docs/containers.md sections 11 and 15, and the spec (`spec/sandbox.md`, `spec/cli.md`, `spec/abi-linux.md`, and `spec/machine.md`). Set `status: implemented`.

## Open issues

- **IPv6 for the alias.** 169.254.0.1 reaches the host's 127.0.0.1 only. A host service on `::1` alone isn't reachable. An IPv6 alias would need an address that can't be routed and doesn't need a zone, as `fe80::` does.
- **Publishing UDP.** `--publish 'udp!…'`, or `/udp` in the Docker form, would need h9 to keep a flow table per host peer, with a timeout to forget one, and auto-publish would then cover UDP announces too. Both parse, and are usage errors until then. Nothing needs it yet.
- **Forwarding to a 9front service.** A Unix forward reaches a Linux program's socket. A host socket could as well be joined to a 9front server's `/srv` post, or to a 9P service, for host tools that speak 9P over a Unix socket, but which of those a host connection should mean isn't clear yet.
- **Paths with `!` or `:`.** A Unix path in the Plan 9 form can't contain `!`, and in the Docker form can't contain `:`. Either form can carry what the other can't, which covers every path but one with both.
- **A page reaching a guest server.** On the web host, `--publish` could hand the page a `MessagePort` per connection, through [port-streams](epoch-0/port-streams.md), for previews of dev servers in a page.
- **Linux DNS names.** Programs that resolve with their own DNS client, not `/etc/hosts`, won't find `host.h9.internal`. Whether h9 should answer for it there depends on h9 seeing those queries, which it doesn't today.

## Updates

- 2026-12-03: Revised while proposed, from a look at another runtime's publishing (Background). `--publish` gains port ranges, Docker's `-p` form beside the Plan 9 one, and Unix socket forwards (host socket to guest socket, and host port to guest socket), which connect to a guest path through `#s` rather than putting Unix names in the loopback table. `--auto-publish` is new: the loopback table publishes each announced TCP port on the host's 127.0.0.1 as it's announced, up to a cap of 64. UDP publishing stays an open issue.
