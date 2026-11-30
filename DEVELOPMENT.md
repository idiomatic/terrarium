# Development

How terrarium is built, tested, and released, and what comes next. The requirements are in [AGENTS.md](AGENTS.md), and how the parts work is in [core/README.md](core/README.md).

## Routine

When each routine task was last done, and the commit it looked at, so the next covers what came after.

| Task | Done | Commit | Notes |
| --- | --- | --- | --- |
| Code review | 2026-11-23 | `8f49127` | All the code (about 13,000 lines), in five parts; 66 findings (4 high, about 25 medium), fixed through `bf7a333`, one wrong (`LayerLock.isFree` is used); those left are under [Open](#open) |
| Security audit | 2026-11-30 | `36b3abb` | All the code, in three parts (the host's parsing of guest and image bytes; local access, secrets, and CI; the guest helper and recipes); its one high finding fixed in `7256995`, the rest under [Open](#open) |
| Documentation audit | 2026-11-30 | `36b3abb` | [AGENTS.md](AGENTS.md) against the code, and every other doc; findings under [Open](#open) |

## Building

```
zig build
```

This builds the guest helpers in Zig, the Swift modules, and `zig-out/bin/terrarium`, with the helpers linked in and signed with the virtualization entitlement. It needs macOS 27 on Apple silicon, Xcode, and Zig 0.17 or later; nothing from Homebrew.

## Testing

```
zig build test
```

This runs everything that needs no VM: the core's layering, its unit checks, the MCP server's protocol, `pull`'s conversions, and the docs' links. CI runs the same on every push. The `live*.py` checks boot real guests, so they run by hand; [tests/README.md](tests/README.md) lists what each covers and what it needs.

Set `TERRARIUM_SUPPORT` to a temporary directory to keep a test's images, layers, and VMs out of your own.

## Releasing

1. Set the version in `cli/Version.swift` and `cli/Info.plist` (`tests/mcp.py` checks that they and the MCP server agree).
2. Rename the changelog's Unreleased section to `X.Y.Z (DATE)`; the release's notes are that section, and a tag without one fails.
3. Commit, tag `vX.Y.Z`, and push both. CI checks the tag against the version, builds, tests, and publishes `terrarium-vX.Y.Z-macos-aarch64.tar.gz` with its SHA-256.

CI skips a push or pull request that changes only documentation (Markdown, SVG, and `docs/`), and with it the docs check, so run `zig build test` before pushing one. A tag push always runs.

## Next

### To build

* **Apple containers on a named network** (to investigate): `container` (1.7.1) makes its networks with its own `container-network-vmnet` plugin and offers no public way to get one's serialization, so joining one means using its private XPC service (`apple/container` is open source), which may change with any release; a container cannot join a network it did not make. Meanwhile, containers on its default network (`192.168.64.0/24`) are reachable from terrarium VMs, as znfsd uses.
* **Held VNC sessions**, so a VM's display is driven and read over connections that last, not one per call (today each `click`, `move`, `type`, and `key` connects, authenticates, and waits 0.1 s before closing, and `shot` connects for each of up to nine samples). Two phases, the first independent of the second:
  * **Phase 1, held input** (the easier): one connection per VM, held by the owner for `click`, `move`, `type`, `key`, and `shot`'s wake nudge. It only sends events and never asks for the screen, so it keeps no framebuffer; a lock serializes calls, so concurrent ones do not interleave; a failed write, or a new port after a Windows reset, reconnects and sends again. The 0.1 s wait before closing goes, since the server takes events in order, and the button state stays with one connection. For other apps that make many quick calls.
  * **Phase 2, a mirror**: one connection per VM keeps an incremental whole-screen request outstanding and applies each update to a framebuffer (as `RFB.follow` does for `record`). It replaces the size watcher's connection (desktop-size notices come with it, and it reconnects after a reset as that does), and a recording reads its frames instead of connecting.
  * **`shot` from the mirror** (phase 2): after the second's wait since input, it waits until no update has come for 300 ms (at most about 2.4 s), then copies the framebuffer under a lock and encodes it; updates covering under about 0.1% of the screen (a blinking caret, a clock) do not count, so they cannot keep it waiting. During a reset it waits for the mirror or says the display is not ready.
  * Costs of phase 2: a framebuffer per VM (16 MB at 2560×1600), and traffic only while the screen changes (3.4 MB of raw pixels in 6 s with the pointer always moving, none when still). To check first: that the mirror matches a fresh connection's full frame, live and in a test, since it is only as true as the server's tracking of changes.
* **`layers` sizes**: each layer's unique bytes against those it shares, from the physical extents (`F_LOG2PHYS_EXT`), so `layers` shows what `rm` would free. Today DELTA and CHAIN are the allocated bytes of a bundle's own files and of its clones.

### Open

From the security audit:

* **Any vsock peer reaches the helper** (medium; high on Windows if confirmed): neither helper checks the peer's CID, so a process in the guest that can connect to the guest's own CID (Windows `viosock` loops back; Linux with `vsock_loopback` loaded; macOS unknown) gets the helper's rights: root, `sudo`, or the elevated administrator. Accept only CID 2, the host.
* **The Windows helper's folder is likely writable by any user** (medium, to verify with `icacls`): `C:\terrarium` inherits Authenticated Users' modify right from `C:\`, and its helper runs elevated at every logon. `SetupComplete.cmd` should reset its ACL.
* **The Windows install's result is read by mounting the guest's boot disk** (medium): the host mounts a file system the guest wrote, and reads `install.log`, which could be a symlink. Read the FAT volume in-process, or report the result on the console as the Alpine install does.
* **`--password` is in `__serve`'s arguments** (medium with other accounts on the Mac): `ps` shows it to them. Pass it in a 0600 file in `vms/<id>/`, which would also allow `start --password -`.
* **A small image can fill the disk** (low): a qcow2's tables can point every cluster at one data cluster, and `.xz` and `.gz` expand too; `pull` should check free space.
* **A crafted Windows ISO crashes or stalls media building** (low): a WIM offset with its top bit set traps, and the edition regex is quadratic on unclosed tags.
* **The macOS install's SSH trusts any host key and the newest lease for the MAC** (low): a VM on the NAT network that spoofs the address gets the password. Pin the key on first use in `vms/<id>/`, and use `Networks.lease`'s unexpired, in-subnet lease.
* **Guest-controlled files grow without limit** (low): `console.log`, `logs` (read whole), and `get`.
* **A guest user can serve port 4242 while the helper is down** (low): Alpine's OpenRC service does not restart it.
* **`put` and `get` follow symlinks as the helper** (low), and **`put` sets the mode, setuid included, before the data arrives** (low).
* **The helper allocates a frame's declared length before reading it, with no limit on connections or a read timeout** (low).
* **Windows commands inherit the helper's sockets** (low): set them not inheritable.
* **Layer bundles and the Windows ISO's `install.wim` may be symlinks** (low): a layer from elsewhere could hand the guest a host file as a disk. Require regular files.
* **Saving into a world-writable directory** (low): the partial bundle's name is predictable and its files 0644, and lock files are opened without `O_NOFOLLOW`.
* **The support directory takes the umask** (low): fine under `~/Library` (0700), not under a shared `TERRARIUM_SUPPORT`; make it 0700.
* **Guest text reaches the terminal unfiltered** (low): strip control characters from the error and log text terrarium prints itself; `exec` output stays raw.
* **CI** (low): actions pinned by tag, not commit; no `permissions:` block; Zig from Homebrew, unpinned.
* **Hardening**: the control socket could check `getpeereid`; the extracted virtio-win drivers are not checked again after their ISO's hash; the helper's instance ID should be 16 hex digits; the Alpine install's `echo` of the password should be `printf`.

From the documentation audit:

* **Walkthroughs that fail**: [docs/linux.md](docs/linux.md) and [docs/verbs.md](docs/verbs.md) name a layer `alpine`, a prefix of the image's name, which is refused; [docs/windows.md](docs/windows.md) and [core/README.md](core/README.md) leave out `VM`; [docs/macos.md](docs/macos.md)'s `shutdown` needs `sudo`; [docs/verbs.md](docs/verbs.md)'s `--provision alpine` layer of a live ISO has no helper.
* **Stale or wrong statements**: [README.md](README.md) still says VNC has no authentication, lists no `combustion`, and lacks "How it was made"; [DEVELOPMENT.md](DEVELOPMENT.md) says docs-only pushes skip the docs check; [docs.yml](.github/workflows/docs.yml) runs on pushes to `main` only, not every push; [ui/README.md](ui/README.md)'s menus are incomplete; [tools/README.md](tools/README.md) polls `exec` instead of `wait`; the specifications index misses Combustion and vmnet.
* **[AGENTS.md](AGENTS.md) contradicted by the code**, where the code is wrong: a flag given twice is accepted; MCP `args: null` is refused; `key` refuses `ctrl++`, which `Input` accepts; `ps` shows `tweaking TWEAK` before the helper answers. Where the spec is: both Linux tweaks "after any others"; the CPU and memory defaults; VirtioFS, unused; `Remote.exec`, now `Remote.stream`; `nocloud-password`; a newer layer `version`; the flush note only for guests given a helper; nocloud's two misreads from 12; MCP's integer and array types; what `zig build test` runs.
* **Unstated in [AGENTS.md](AGENTS.md)**: exit codes and `help`; `start`'s time limits; `--tweak`'s 10-minute wait and its rerun after a Windows reset; `rmi` of an image a VM uses (a later commit fails); key names; `pull`'s HTTPS upgrade; `get`'s partial file; `network`'s other lock files.
* **Spec trivia and repeats**: passwords "printed once" in four places, `--accept-license` in three; `__serve`'s argument list, overlay colors, and Send Key items belong in READMEs.
* **Code rules**: `--tweak` and the pre-commit flush pass helper frames to themselves over a `socketpair`, and option values stay strings, parsed again where used (no serialization within a process); owner requests are dictionaries read field by field; the helper's tests start raw threads, not `std.Io` tasks.
* **Links and wording**: bare file names in [cli/README.md](cli/README.md), [ui/README.md](ui/README.md), [guest/README.md](guest/README.md), [tests/README.md](tests/README.md), [tools/README.md](tools/README.md), [core/README.md](core/README.md), and the recipe READMEs; "cancelled" and "greyed"; Windows display findings in two places; [core/README.md](core/README.md)'s "Known gaps" belong here.

From earlier:

* **A VM still starting, taken for a dead one** (from the code review): a directory under `vms/` with no `info.json` yet is removed after 5 s. The processes `start` spawns no longer sweep, which closes the case reported; deciding liveness by a lock the owner holds from the start would close it for good.
* **A macOS guest's commands can inherit a connection** (from the code review): macOS has no `accept4`, so a command the helper spawns between another connection's `accept` and its close-on-exec can hold that connection open, hiding its host's hang-up.
* **A helper that crashes mid-`put` leaves its partial file** (from the code review): partial names are unique per put (`<path>.terrarium-partial.<instance>.<n>`), so nothing reuses or removes one a crashed helper left.
* **Untested fixes** (from the code review): `install.cmd`'s new failure checks (a full Windows install), and the `run` window's fit to a screen smaller than its starting size.
* **A quiet hang**: `dotnet build` in a Windows guest once sat idle for 13 minutes with no child process, then ran normally after a kill and a rerun with `-nodeReuse:false`. Nothing points at terrarium, but it is not known whether the helper's session (a hidden `Start-Process` with redirected output) or its job object keeps MSBuild's reused nodes waiting. If it does, `exec` could set `MSBUILDDISABLENODEREUSE=1` on Windows.
* **Live checks leave files behind**: one `live*.py` check, which moves a `--continue` VM's layer away, uses the real support directory, so each run leaves the VM's files in `unsaved/`. It should run with `TERRARIUM_SUPPORT` set, or remove them.

### Not planned

Layers:

* **`squash L L`**, replacing L in place by swap, as `commit --continue` does. Depth comes from `--save` chains, whose squash can take the next name; squashing a single layer gains little (1.47 GB to 1.37); and it would replace a layer other sessions may use and make a running `--continue` VM's save fail. `squash L L2`, `rm L`, and a rename do it by hand, and the swap is cheap to add if wanted.
* **`dedupe`**, replacing files of the same bytes with clones of one copy, for a layer that came back from another volume with its own copy of an ancestor. It is rare, such a copy costs only its allocated bytes, and proving two files alike safely takes grouping by UUID and size, comparing physical extents, hashes kept in extended attributes, and reading both (size and modification time prove nothing). Removing the copy and cloning the layer again with `cp -c` does it by hand.
* **Merging from the root end**: a child records its parent's UUID, which a merged layer would not have, so `squash` merges only what is above ANCESTOR.
* **Whether Finder keeps an ASIF file's holes**: not tested, since Finder could not be scripted, and the advice in [docs/layers.md](docs/layers.md) does not depend on it.
* **An ASIF parser**, for lack of a strong use. The format is documented by the community (<https://github.com/huven/asif-format>, header version 1, CC0), and a throwaway parser read two real layers' chunk counts as `diskutil` did; if one is built, collect that page in [docs/specifications](docs/specifications/README.md). Only a parser would allow a `compact` verb (punching holes) or per-chunk fingerprints. A partial chunk can have physical chunk 0, which is the header, and must be skipped: punching it destroyed a copy's header, and `diskutil` then took the copy for a RAW image. Work on a clone, check every sector, then swap.

Guests (requests from an agent driving terrarium over MCP to build a Windows app):

* **Toolchain recipes** such as `windows/dotnet` or `windows/zig`. A layer already does it (start, `exec` the installers, `--save`), and recipes would tie terrarium to each toolchain's versions and download sources. Tweaks stay settings that are safe to run again.
* **A project config file** naming an image, memory, tweaks, and setup commands. A project's own script, or a line in its docs (`terrarium start LAYER --tweak … --ephemeral`), says as much; a file would add rules for finding it and a second way to give every option.

Recording:

* **Sound in recordings.** A synthesized click sound, as Camtasia, ScreenFlow, and Screen Studio add from a sample, would be noise in a quiet video; `--clicks` shows clicks instead. The guest's own sound cannot be taken from Virtualization, whose only output sink plays on the Mac's speakers: a Core Audio process tap on the VM's process (`CATapDescription`, muted to the speakers) could capture it, but it needs the System Audio Recording permission, a sound device added at start (`start --audio`, against running VMs without audio), and a virtio sound driver, which Windows on ARM may lack; and guests rarely sound on a click.

## Measurements

What was found about ASIF layers on macOS 27, with a Windows and an Alpine guest, beyond what the built features record:

* **UUIDs**: an ASIF file's UUID and stable UUID are in its header and survive a clone, a copy, and the guest's writes (a 50 MB write changed neither), so a differing UUID proves the bytes differ and a matching one proves nothing. The header and the directory sequence numbers did not change across two writes either.
* **Parent**: a layer records its parent's UUID in its header, at offset 0x50.
* **Sparseness**: an ASIF file is partly sparse on disk (a child layer: 973 MiB long, 438 MiB allocated).
* **The VNC server's address**: `_VZVNCServer` listens on `*:PORT` and has no initializer or property for an address; from inside a guest, the VM network's gateway (`192.168.64.1`) reached it. Binding its listening socket to `lo0` (`IPV6_BOUND_IF`, found by its port and no peer, since `SO_ACCEPTCONN` is unsupported) succeeded and filtered nothing: the kernel applies a bound interface to incoming packets only on interfaces that restrict receiving. VNC authentication is what keeps it closed: offered only security type 2, a wrong answer gets no further.
* **Retina display mode**: a macOS guest given a 2560x1600 display at 220 ppi picked a HiDPI mode (it looked like 1280x800) with no setting, and clicks landed at the 2560x1600 coordinates. Ubuntu 26.04's GNOME 50 drew 2560x1600 at 1x until `gdctl set --logical-monitor --primary --scale 2 --monitor Virtual-1` (as the session's user), which took effect at once. A Windows guest stayed at 1024x768 (see [docs/windows.md](docs/windows.md)). `shot` took 11.8 s at 2560x1600, against 1.6 s at 1280x800, when it encoded a PNG per sample; encoding only the frame returned made it 1.45 s at 2560x1600 (4.2 MB) and 1.7 s at 1280x800 (1.35 MB), on a still macOS desktop.
* **Named networks**: vmnet takes the host's address (`.1` of a /24) as a network's subnet address and reports its own networks so; given the network's address (`.0`), it makes a network on which no interface starts. A network made by one process and rebuilt from its serialization (two data fields, no Mach ports) by another starts interfaces only while the maker holds it, and needs only `com.apple.security.virtualization` (unsigned, `vmnet_network_create` fails). Its DHCP is the Mac's `bootpd`. Killing the holder with SIGTERM while VMs were on it cut them off and left the subnet usable; with SIGKILL, vmnet kept the subnet after the VMs stopped (`vmnet_network_create` 1001), so a network could not start on it again; other subnets still worked. macOS's `ifconfig` showed a vmnet NIC's MAC as `02:00:00:00:00:00`. Windows put the new network in its Public firewall profile, dropping pings until it was made Private.
* **The VNC server's frames**: a Windows guest draws its pointer into the framebuffer; a macOS guest's is not in it, and the server sends no cursor shape even when the cursor pseudo-encoding is asked for. A still screen sends no update at all; with the pointer moving 60 times a second, updates came about 12 a second (84 ms apart), as small rectangles (3.4 MB of raw pixels in 6 s).
* **Chunks**: in a booted Windows child, 24 of 971 written chunks equal the parent's (2.5%), and 498 of 721 partial chunks hold under 128 KiB of valid sectors. Punching holes over the invalid 4 KiB runs changed no readable sector (1630 of 1630 chunks identical, and the guest booted from it) and freed 79 MiB of 438 (18%).
