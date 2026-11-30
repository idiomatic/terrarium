# Windows guests

## Walkthrough

You need Microsoft's Windows 11 ARM64 ISO from [its download page](https://www.microsoft.com/software-download/windows11arm64); the link expires, so save the file. The first install downloads the virtio-win drivers and builds about 9 GB of installer media once per ISO. The install makes an administrator (`terra`, or the name `--user USERNAME` gives) with automatic login; `terrarium run` prints its random password once, and `--password -` asks for one instead. Pull the ISO once (the name `terrarium images` then lists is the one the commands below start):

```
terrarium pull ~/Downloads/Windows11_Client_arm64_en-us_26300_9457.iso
```

### Make `windows11-base`, interactively

`windows11-base` is Windows installed and through its setup phase, with the account, automatic login, and the helper, and nothing else: the base other layers start from, as `macos-27.2-base` is for macOS. Making it takes two runs, each in a window: the install, then Windows' first boot.

**1. Install.**

```
terrarium run Windows11_Client --install windows \
  --memory 4096 --save windows11-base
```

1. The window shows the firmware, then Windows Setup's boot. Leave the keyboard and mouse alone for the first minute and a half: terrarium types a few spaces (to boot from the installer), then Shift+F10 (about 62 s in, opening a command prompt over Setup's first screen), then `C:\install.cmd` (about 70 s in).
2. The command prompt shows the install script working: it finds the Professional edition, applies it to the disk, adds the virtio drivers, and makes the disk bootable. It takes about 4 minutes, then shuts the VM down.
3. The window closes and `--save` saves the root layer `windows11-base`. A step that failed shows the end of the install's log instead, and nothing is saved.

The root layer boots without the ISO, but Windows has not yet set itself up.

**2. Set it up, once.**

```
terrarium run windows11-base --continue --memory 4096
```

1. The first boot takes about 3 minutes, shows *Getting ready*, and restarts once by itself.
2. It stops at Microsoft's license page; reading it and pressing *Accept* is your agreement to Microsoft's terms. (An install with `--accept-license` agreed already and shows no page.)
3. Windows logs in as the account and shows the desktop. The helper starts at that logon; from another terminal, `terrarium wait ID` (the ID `terrarium ps` lists) prints `ready` once it answers.
4. Shut Windows down from its Start menu. The window closes, and `--continue` saves the run back into `windows11-base`, so the base is set up and its chain does not grow.

From then on, `terrarium run windows11-base` starts at the desktop. Give each use its own layer rather than changing the base: `--ephemeral` (or no option, and *Stop Without Committing*) discards the work, and `--save NAME` keeps it as a child.

**3. Optionally, a quiet child.** Tweaks that hide Edge's first-run experience and turn off sleep, the lock screen, and the screen saver, kept apart from the base:

```
terrarium run windows11-base --memory 4096 \
  --tweak edge-quiet --tweak no-sleep --tweak no-lock \
  --save windows11-quiet
```

The tweaks run once the helper answers; shut Windows down from its Start menu, and the window closes and saves `windows11-quiet`, a child of `windows11-base`.

**If it stalls.** A window that stays on the Windows logo with no spinner for more than a few minutes during step 1 is the hang recorded in [DEVELOPMENT.md](../DEVELOPMENT.md#open); close the window, which discards the install. During step 2, closing the window before the desktop appears saves an unfinished setup into the base, so let it finish, or start over from step 1.

### Use it

**Interactive, ephemeral.** Run the base and close the window:

```
terrarium run windows11-base --memory 4096
```

Nothing you do is kept: the VM writes to a delta of its own, which is discarded when the VM stops. If the guest wrote to its disk, closing asks first, and *Stop Without Committing* (Command-D) confirms the discard.

**Interactive, persistent.** Give `--save` to keep what you do, which saves a child and leaves the base unchanged:

```
terrarium run windows11-base --memory 4096 --save win-work
```

Closing the window saves the layer `win-work`. Without the flag, choose *Commit…* (now) or *Commit When VM Stops…* from the *File* menu, or *Commit…* in the closing sheet. A `--tweak` passed to `run` applies as soon as the helper answers, rather than after you have started working. To keep working in `win-work` itself, use `--continue` (or `--clone` for a sibling); see [Layers](layers.md).

**Headless.** The same layers, driven by commands:

```
id=$(terrarium start Windows11_Client --install windows \
       --accept-license --memory 4096 --save windows11-base)
terrarium wait $id --down --timeout 1800
id=$(terrarium start windows11-base --continue --memory 4096)
terrarium wait $id --timeout 900
terrarium exec $id shutdown /s /t 0
while terrarium ps | grep -q $id; do sleep 5; done
id=$(terrarium start windows11-base --memory 4096 \
       --tweak edge-quiet --tweak no-sleep --tweak no-lock \
       --save windows11-quiet)
terrarium exec $id shutdown /s /t 0
while terrarium ps | grep -q $id; do sleep 5; done
```

1. `--accept-license` is your agreement to Microsoft's terms for this install, and terrarium says so; without it, the setup run stops at the license page, which you press with `terrarium shot $id > screen.png` and `terrarium click $id 866,656` (coordinates are pixels of the `terrarium shot` image).
2. The installer shuts the VM down when it finishes, which is when `--save` saves `windows11-base`.
3. The `--continue` run is Windows' setup phase; `terrarium wait` returns once the helper answers at the desktop, and the shutdown saves it back into the base.
4. `terrarium start` with `--tweak` returns once the tweaks have run; the shutdown saves `windows11-quiet`.
5. After a shutdown, the loop waits for the VM to stop, which is when its save is written; `terrarium wait --down` would return sooner, once the helper stops answering. (After the install, which has no helper, `wait --down` waits for the stop.)
6. `terrarium exec` runs as the account (`terra` unless `--user` says otherwise), elevated, in the automatic-login session.

How `--install windows` works, and what it took, is in [core/recipes/windows/README.md](../core/recipes/windows/README.md).

## Good to know

* **Disk use.** `--disk` (40 GB by default) is the guest's size, not what it takes: the disk is sparse, and a clean install uses about 16 GB. A guest with a development toolchain on it took about 23 GB.
* **The network.** The guest gets its address and DNS from the NAT's DHCP. Setting the adapter's DNS servers (`Set-DnsClientServerAddress`) and resetting it left one guest on a `169.254.x.x` address until `Restart-NetAdapter`; leave DHCP and DNS alone. A lookup of `api.nuget.org` also failed once through the guest's resolver while other names resolved.
* **Display size.** The guest comes up at 1024x768, and its display driver's *Display resolution* setting is grayed out, so a `shot` is at most 1024 pixels wide. Checked on 2026-11-09 in a throwaway boot of a fresh guest, without a fix: Windows sees two monitors on the one Red Hat VirtIO GPU, `\\.\DISPLAY2`, the primary, at 1024x768 (what the host's VNC server shows), and `\\.\DISPLAY1` at 1280x800 to its right, which is the one size the driver lists. `ChangeDisplaySettingsEx` answers success for 1280x800 and changes nothing; making DISPLAY1 the primary failed when applied. The virtio-win dynamic-resolution agent (`vgpusrv.exe -i`, with `viogpuap.exe`, both copied to `C:\Windows\System32`; the install does not include them) installed and ran, and `terrarium resize` still changed nothing. The driver's `FlexResolution` is already 1. So there is no `--display WxH` yet.
* **Long commands.** `exec` ends the command when its connection ends, and a client may give up on a long call (a build of several minutes) first. Start the command detached, writing a log, and read the log with `get` or a short `exec`; the command must leave the job that `exec` ran it in, which is not tested here for Windows.
