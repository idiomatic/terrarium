# Changelog

## 0.6.0 (2026-11-30)

### Security

* `pull` of a tar archive whose one file was named like a `tar` option (such as
  `--use-compress-program=…`) ran a program of the archive's choosing on the
  Mac; the name is now always taken as a name
* the guest helper served any vsock peer, so a process inside the guest that
  reached it through vsock loopback (Windows' `viosock` allows it; Linux with
  `vsock_loopback` loaded) ran commands with its rights (root, or the elevated
  administrator); it now serves only the host
* a Windows install left `C:\terrarium`, whose helper runs elevated, changeable
  by any signed-in user; `SetupComplete.cmd` now limits it to SYSTEM and
  Administrators. Layers keep the helper and folder they were saved with:
  replace the helper and run `icacls C:\terrarium /inheritance:r /grant:r
  *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F *S-1-5-32-545:(OI)(CI)RX`
* the Windows helper's sockets were inherited by the commands it ran
* `put` gave a file its mode, setuid included, before its data was in; the
  partial file is now readable only by the helper's user until then
* Alpine's helper service is supervised, so a helper that exits is started
  again and its port is not left for another program
* a helper's instance ID is accepted only as 16 hex digits
* to check a Windows install's result, the Mac mounted the boot disk the guest
  had written, handing its file system to the Mac's drivers; terrarium now
  reads `install.ok` and `install.log` from it in-process
* `pull` of a small crafted image could expand it until the Mac's disk was
  full; it now stops while 2 GiB are still free
* a layer could hold symlinks, which handed the guest a file of the Mac's as a
  disk; a layer holding anything but regular files and directories is refused
* a crafted Windows ISO could crash media building (a WIM offset with its top
  bit set) or stall it (image entries without ends), or have a symlink for
  `install.wim`, which was then copied from the Mac; all are refused
* a `--password` given to `start` (over MCP too) was an argument of the VM's
  process for its whole life, where `/bin/ps` showed it to every account on the
  Mac; that process now reads it from a file only you can read, and removes it
* a layer saved into a shared directory (`/tmp`, `/Users/Shared`) was readable
  by other accounts, and a symlink planted at its lock file's path made terrarium
  create a file elsewhere; the bundle is now made for your account alone, and
  lock files are not followed through symlinks
* a support directory that terrarium made took the umask; it is now 0700
* the control socket answers only your account's processes
* a guest's text in an error (a helper's error, an install's log) could send
  the terminal escape sequences; control characters now print as `?`
* a guest could grow its console log, or a file `get` copied out, until the
  Mac's disk was full; the log stops at 64 MiB, and `get` stops while 2 GiB
  are still free
* the macOS install's SSH took any host key and the last lease for the guest's
  MAC address; it now takes the newest unexpired IPv4 lease and keeps the key
  from its first connection for the rest
* CI pins its actions by commit and its Zig by checksum, and its token is
  read-only except where it publishes a release

### Fixed

* a Windows layer saved by shutting down from the Start menu held a hibernated
  kernel (Fast Startup), and reset at the logo in a loop when started with
  other memory; the install turns hibernation off
* `rmi` removed an image a running VM had started from, whose commit then
  failed; it is refused until the VM stops
* `help exec` put `--timeout` before VM, where `exec` does not take it
* a flag given twice on the command line (`--retina --retina`) was taken; it is
  now a usage error, as a repeated option with a value is
* over MCP, `exec` refused `args` given as `null`; it now counts as left out
* `key` refused the chords `ctrl++` and `+`, and modifiers in capitals, that it
  can send; it now checks a chord with the parse that sends it
* `ps` showed `tweaking TWEAK` while still waiting for the guest's helper; it
  now shows plain `tweaking` until the helper answers

## 0.5.0 (2026-11-23)

### Added

* named networks: `start --network NAME[:KEY]` adds a second card on a private
  network that VMs share with each other and the Mac, keeping the NAT card; KEY
  names the VM's role, and `network NAME --reserve KEY=IP` fixes its address;
  `addr VM [NETWORK]` prints a VM's address for scripts; Linux guests get DHCP on
  the new card by the `linux/network-dhcp` tweak
* `start --retina` and `run --retina`: a 2560x1600 guest display drawn at 2x, sharp
  in a `run` window on a Retina screen at the usual size; macOS and GNOME guests
  (by the new `linux/gnome-scale-2x` tweak); not Windows
* held input: `key` and `click` take `--hold MS`, and `--down` and `--up` to hold
  a key or mouse button across other calls, for anything that responds to
  holding one down; the guest repeats a held key as for a physical keyboard

### Changed

* the guest helpers run each connection as a `std.Io` task and do their file I/O
  and waits through it; a `put` or `get` that fails says why in words on Windows
  too, where it gave an error number; layers keep the helper they were saved
  with until it is replaced

### Fixed

* a VM joining a network as `network --remove` looked at it was told another VM
  had its role; it is now told the network is being removed
* `ps` and other commands no longer remove a VM whose `info.json` they cannot
  read (one written by another version of terrarium); unknown recipe names, guest
  kinds, VM states, and display or commit requests are refused, not taken for a
  default
* `wait --reboot` could miss a restart and wait out its timeout; `addr` could
  overrun `--timeout`; a network named `nat` hid the NAT address; `resize` took
  `1280xx800`; an option given twice quietly took its last value
* over MCP, an argument given as `null` was refused, an empty clipboard came back
  as "(nothing)", and `logs` was not limited in size
* the `run` window did not shrink to fit a small screen, and Share Clipboard could
  clear the Mac's pasteboard when the guest's clipboard was empty
* a `shot` could return a partly black screen; a `network` change made as a
  network started could be lost; a damaged or newer layer was said to need
  reinstalling; a tar archive's one file was not found when its name held `[`
* a VM started with `--continue` that was committed while it ran could not save
  again: its save when it stopped failed, and its work went to `unsaved/`
* `stop` could hang when a commit's pause failed, answered `ok` when the scheduled
  save failed, gave no answer to a second `stop`, and gave up after 10 s on a VM
  still saving
* work that could not be moved to `unsaved/` was deleted; it now stays in
  `vms/<id>/`
* a macOS install was saved without asking the guest to write its disk first
* `ps` could remove a VM that was still starting, and the cleanup of abandoned
  files could remove a layer or image with `.partial.` and a number in its name
* two VMs could both reserve one layer name if one released it as the other took
  it; cancelling a save in the window kept its name reserved
* a VNC connection that failed while connecting closed its descriptor twice, which
  could close another connection's; an MCP cancel or `exec --timeout` arriving as a
  command ended could cut another call's connection the same way
* a `pull` that failed held its scratch file's space until the MCP server exited
* a `record` whose start timed out kept recording with nothing to stop it
* `shot` encodes only the frame it returns, not each sample it compares, so it
  is quicker, most of all on a large display
* a VM that failed before it ran (a bad layer, say) could leave `start` saying only
  "the VM's process exited"; it now says why
* `exec` on a Linux or macOS guest now kills a command that closed its output when
  the caller goes away or `--timeout` runs out; before, it was left running
* two `put`s to one guest path at once could mix their files; now the file that
  lands is one of them, whole
* the guest helper no longer spins when it cannot accept connections, and on
  Windows it can no longer end the wrong process as a command finishes; `exec`
  answers with an error, not silence, when waiting on the guest fails, and a
  helper that stalls partway through a frame no longer holds `exec` past
  `--timeout`; the host also refuses clipboard text over 1 MiB from the guest
* tweaks and the Windows install no longer hide a failed step: the Windows
  install stops when its drivers or its registry change fail, the Windows tweaks
  keep a key's other values and check each `powercfg`, the macOS and Linux tweaks
  fail when a command does, and `linux/ubuntu-no-welcome` fails when the window
  never opens; `linux/network-dhcp` waits 60 s in all, not per card, and
  `linux/gnome-scale-2x` no longer scales the login screen instead of the session;
  `macos/no-screensaver` and `macos/quiet-setup` no longer time out just after boot

## 0.4.0 (2026-11-12)

### Added

* `record VM PATH` writes a video of the screen (H.264, `.mov` or `.mp4`) until
  `record VM --stop`, `--max-seconds`, or the VM stops; a still screen adds no
  frames; the pointer is drawn for guests that do not draw it, `--clicks` marks each
  click with a dot and a ring, and `--crop X,Y,W,H` keeps part of the screen
* input at human speed: `type --interval MS` pauses between characters,
  `move --duration MS` and `click --duration MS` glide the pointer, and
  `click --drag-to X,Y --duration MS` drags at that pace

### Fixed

* security: a VM's screen could be seen and driven, with no password, from any
  machine on the network and from any guest, since the VNC server terrarium reads
  it from listens on every address; it now asks for a random password that only
  the VM's own process knows
* the MCP `shot` note no longer says a macOS guest's pointer is in the image

## 0.3.0 (2026-11-12)

### Added

* `squash LAYER NEWLAYER [--onto ANCESTOR]` saves a layer that reads as LAYER but
  descends from ANCESTOR (default: the chain's root), with no VM; starting a layer
  more than 32 deep suggests it
* `start` and `run` take `--by NAME`, who started the VM (default `window`, `cli`,
  or `mcp:CLIENT:PID`), and `ps` shows it as BY, marking the caller's own over MCP
* `exec --timeout SECONDS` kills the command after that long, with a line on stderr
  and status 124
* a `--continue` save of a VM that wrote nothing no longer replaces the layer (it kept
  no change but got a new `id`): `commit --continue` says `unchanged`, and a stop
  notes it

### Changed

* the MCP server's instructions tell an agent that a VM the user runs in a window
  (`run`) is in `ps` and can be observed and driven alongside the user

### Fixed

* a layer saved or started across volumes no longer takes its whole length on disk:
  the copy keeps an ASIF file's holes; and `--clone` or `--continue` from a layer on
  another volume no longer fails to copy its delta
* a long `click --scroll` (about 1,800 notches or more) no longer fails with "the
  VM sent no reply": the client waits as long as the scroll takes, and a real
  timeout says "the VM did not reply within N seconds"

## 0.2.0 (2026-11-10)

### Changed (incompatible)

* every verb that acts on a VM takes it first, as `VERB VM [REMAINDER]` (`exec VM
  COMMAND`, `shot VM`, `stop VM`, `commit VM LAYER`), with no default: the `--vm`
  option and the fallback to the only running VM are gone, and the MCP argument
  is `vm` for `stop` and `commit` too (it was `id`), required on every VM tool

### Added

* `layers` lists a layer a running VM will save, under its parent and marked
  `(saved when VM ID stops)`, and marks one it will replace
* a save no longer misses what the guest has not flushed: before a `commit`, or a
  stop with a save scheduled, terrarium asks the guest to write its disk
* CI: a release's notes are the changelog's section for its version, so the
  section must exist before the tag is pushed

## 0.1.0 (2026-11-10)

First release.

* boots macOS, Windows, Linux (Alpine, Debian, Fedora, and Ubuntu), and other
  guests on Apple silicon with the Virtualization framework, and drives them
  from the command line or from an agent: screenshots, clicks, typing, keys,
  `exec`, `put` and `get`, and the clipboard
* the verbs are also a stdio MCP server, `terrarium mcp`
* installs from ISOs and restore images (`--install`) or readies a live image
  (`--provision`), then saves what a VM does as stackable layers (`--save`,
  `--clone`, `--continue`, `commit`, `layers`, and `rm`)
* tweaks quiet a guest's settings and prompts (`tweak` and `--tweak`)
* `terrarium version` and `--version` print the version
* CI on a macOS 27 arm64 runner, and a `v*` tag publishes a release
