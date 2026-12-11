# airtight-box

Persistent, rootless Podman containers for self-contained development
environments. Each box has its own home, its own network namespace, no
capabilities for the development user, and SELinux stays enforcing. A box
can still use the GPU, open Wayland windows on your desktop and use KVM.

It is written for agentic development on your own projects: install what a
project needs inside a box, let coding agents work there, and keep your host
account, credentials and other projects out of their reach.

`airtight-box` is a single Bash script. It was previously called
`podman-isolated.sh` (see [Compatibility](#compatibility)).

## What it protects, and what it does not

A box limits the damage an agent can do when something goes wrong: a prompt
injection hidden in a web page, issue or README it reads, a malicious install
script in a dependency, or a plain mistake such as `rm -rf` in the wrong place.

- The box sees only its own home (`/home/NAME`, stored on the host in
  `~/airtight-home/NAME`), never your real home, `~/.ssh` or browser profiles.
- The development user has no capabilities and runs with
  `no-new-privileges`. In `isolated` home mode it is not even your host UID.
- Host D-Bus, X11, the Podman socket, `ssh-agent`/`gpg-agent` sockets and
  your runtime directory are never mounted. The host D-Bus session bus in
  particular would let a box start processes on the host through systemd.
- SELinux confines every box (`container_t`, or the dedicated
  `podman_isolated.process` domain for Wayland and KVM boxes), so a process
  that escapes the container still cannot read your home files.

What it does **not** do:

- **It is not a virtual machine.** Boxes share the host kernel; a kernel
  exploit is a way out. For code you do not trust at all, use a VM.
- **Network access is open.** Boxes use `pasta` with the host address
  mapping and port forwarding disabled (and no `host.containers.internal`
  name), but other hosts on your LAN may still be reachable, and an agent can send out any secret that is inside its box.
  Give agents tokens scoped to one project, easy to revoke.
- **Code comes back to the host.** Review scripts, build files and Git hooks
  written by an agent before you run them outside the box.
- **GPU access widens the kernel surface** (the GPU driver). Use `--gpu none`
  when a project does not need it.

## Requirements

- Linux with cgroups v2, rootless Podman 5 or newer, the `crun` runtime and
  `pasta` (Fedora package `passt`). Developed on Fedora Silverblue.
- Optional, by feature:

| Feature | Host packages |
| --- | --- |
| Wayland GUI or KVM with SELinux enforcing | `udica` (container policy templates) |
| Waypipe GUI | `waypipe`, `python3` |
| Weston GUI (`isolated`, `headless`) | `weston` |
| NVIDIA GPU | `nvidia-container-toolkit` with a CDI spec (`nvidia-ctk cdi list`) |
| SSHFS access to isolated homes | `fuse-sshfs` (and `sftp-server` in the box) |
| `--sudo-session` | `jq`, `flock`, `stty` |
| TAB completion | `bash-completion` |

## Install

```bash
install -m 0755 airtight-box ~/.local/bin/airtight-box
airtight-box --install-completion   # then open a new terminal
```

## Quick start

```bash
# Create a box from the default image (fedora:latest)
airtight-box myproject

# Or from a distribution, a tag or any image, with package management allowed
airtight-box myproject ubuntu:24.04 --packages

# Work in it
airtight-box --enter myproject
airtight-box --root-run myproject apt-get install -y build-essential

# Lifecycle
airtight-box --stop myproject
airtight-box --start myproject
```

Creating a box runs a short bootstrap in a disposable container (account
setup, `/etc/hosts`, basic tools with `--packages`), then creates the real
box. The development user is **named after the box**, like its home
(`myproject`, `/home/myproject`), with UID/GID 1000. The box name must
therefore also be a valid user name: lowercase letters, digits, `-` and `_`,
starting with a letter or `_`, at most 32 characters. If the image already has
a user with UID 1000 (`dev` in the
[common-container](https://github.com/paolo-santucci/common-container) images,
`ubuntu` in the official Ubuntu images), that account is renamed; a name the
image already uses for another account or group (`daemon`, `users`, ...) is
refused.

The box's `/etc/hosts` is written by the bootstrap: `localhost`, and the box's
name on `127.0.1.1`, so tools that look up the hostname (`sudo`, Java, Gradle,
many test suites) work. Podman's own management of the file is disabled
(`--no-hosts`), so there is no `host.containers.internal` entry pointing at
your host.

Plain `podman start`, `stop` and `exec` keep working on every box.

## Options

```text
airtight-box NAME [DISTRO[:TAG] | IMAGE] [options]
  --image IMAGE                 Custom OCI image (fully qualified recommended)
  --distro NAME / --version TAG fedora, ubuntu, debian, archlinux, alpine,
                                opensuse, opensuse-tumbleweed, almalinux, rockylinux
  --home-mode isolated|shared   Default: isolated
  --gpu auto|intel|nvidia|both|none  Default: auto
  --gui none|native|waypipe|wayland|isolated|headless  Default: none
  --kvm                         Pass /dev/kvm (headless emulator tests, VMs)
  --packages                    Allow root package management (--root-run)
  --bootstrap auto|minimal|dev  Default: dev with --packages, minimal otherwise
  --shell auto|/bin/bash|/bin/sh
  --memory SIZE  --cpus N  --pids N   Defaults: 8g, 4, 512
```

`airtight-box --help` describes every option and action in detail. All
settings are fixed when a box is created; changing them means recreating the
box. The home directory is reused and never deleted.

### Home modes

- **isolated** (default): the box runs with subordinate UIDs. On first use the
  home is relabelled for SELinux (`:Z`) and its ownership remapped (`:U`).
  Read the files from the host with `airtight-box --mount NAME` (SSHFS through
  `podman exec`, no SSH daemon or network port).
- **shared**: the development user is mapped to your host user, so you can
  open `~/airtight-home/NAME` directly from the host. You lose UID separation,
  but the rest of your home is still not mounted.

Homes live in `~/airtight-home` (`~/podman-home` before). When you create a
box and its home is still in `~/podman-home/NAME`, the script moves it to
`~/airtight-home/NAME` (with `podman unshare`, because an isolated home
belongs to subordinate UIDs). Boxes created before the change keep using
their old path until you recreate them.

### Resources

The defaults suit command-line work. Android builds and the emulator need more
room, and the `--pids` limit also counts threads:

```bash
airtight-box android-dev --pids 4096 --memory 16g ...
```

## GUI

| Mode | How | Notes |
| --- | --- | --- |
| `wayland` | Bind-mounts the host Wayland socket file | Recommended. Start apps from any shell in the box, multiple windows, GPU buffers. Needs the SELinux domain below |
| `waypipe` | `airtight-box --gui-run NAME APP` forwards one app over the `podman exec` stdio channel | No policy changes: only bytes cross the boundary. Buffers are copied |
| `native` | Passes one Wayland connection to `--gui-run` | Usually blocked by SELinux in enforcing mode |
| `isolated` / `headless` | A Weston compositor per box (`--gui-start`, `--gui-stop`) | Nested window or headless output |

In `wayland` mode the script labels your session's Wayland socket
`podman_isolated.wayland_socket` each time it starts the box. The box can
write to that one socket only, so the other sockets of your session (D-Bus,
systemd) stay closed even to a process that escaped the container. Start these
boxes with `airtight-box` (`--start`, `--enter`, `--restart`) rather than plain
`podman start`, which does not apply the label. Boxes start only inside your
desktop session; after you log out and in again, `airtight-box --enter` tells
you to run `airtight-box --restart NAME`.

X11 apps cannot get GPU rendering in a box: it exposes render nodes only,
no DRM primary node and no X server. For the Android emulator and Android
Studio see [KVM and the Android emulator](#kvm-and-the-android-emulator).

## SELinux domain for Wayland and KVM

Boxes created with `--gui wayland` or `--kvm` run in the
`podman_isolated.process` domain. It is built on the udica container templates
and adds only access to the labelled Wayland socket and `/dev/kvm`.

Install it once, starting in learning mode, which is permissive for this
domain only:

```bash
airtight-box --selinux-policy permissive > podman_isolated.cil
sudo semodule -i podman_isolated.cil \
    /usr/share/udica/templates/base_container.cil \
    /usr/share/udica/templates/net_container.cil
```

Use the GUI apps you need for a few days. Optionally run `sudo semodule -DB`
first, so denials that are normally hidden get logged. Then turn the recorded
denials into rules:

```bash
sudo ausearch -m AVC -ts boot | airtight-box --selinux-learn \
    >> ~/.config/airtight-box/selinux-local.cil
```

Review that file. Rules on sensitive targets (home files, SSH, D-Bus, systemd
and similar) are written commented out. Only `(allow process TYPE (CLASS
(PERMS)))` lines and `;` comments are accepted. Then restore hidden denials
with `sudo semodule -B` and install the enforcing policy, which includes your
local rules:

```bash
airtight-box --selinux-policy > podman_isolated.cil
sudo semodule -i podman_isolated.cil \
    /usr/share/udica/templates/base_container.cil \
    /usr/share/udica/templates/net_container.cil
```

Keep the file name `podman_isolated.cil`: the module name comes from it, and
reinstalling under the same name replaces the previous version.

Keep the learning phase short: while it lasts, SELinux does not block anything
in that domain.

## KVM and the Android emulator

**The emulator with a window belongs outside the box.** Its renderer needs an
X display and the GPU through GLX, which a box cannot offer (no DRM primary
node, no X server): it falls back to slow software rendering. Run it, and
Android Studio, in the
[`android-dev-support`](https://github.com/paolo-santucci/common-container/blob/main/docs/android-dev-support.md)
distrobox, build the app in the box and install it from there with
`adb install` (the box's home is under `~/airtight-home/NAME`). Only trusted
Google binaries run in that distrobox, never project code.

`--kvm` is still useful, as an opt-in, for what needs hardware virtualization
**inside** the box:

- a headless emulator (`-no-window -gpu swiftshader_indirect`) for
  instrumented tests that an agent runs without touching your desktop;
- QEMU or other virtual machines used by a project's tests.

It passes `/dev/kvm` (on Fedora mode 0666; boxes keep your host groups) and
runs the box in the `podman_isolated.process` SELinux domain. Without such a
need, leave it off: `/dev/kvm` is more kernel surface.

```bash
airtight-box myapp --image ghcr.io/OWNER/IMAGE:TAG --kvm --pids 4096 --memory 16g
```

## Package management and maintenance

- `--packages` gives the box a small bounding set of capabilities (CHOWN,
  DAC_OVERRIDE, FOWNER, FSETID, SETUID, SETGID, SETFCAP) usable only by
  root sessions you start from the host.
- `airtight-box --root-run NAME COMMAND` runs one administrative command.
- `airtight-box --root NAME` opens an administrative shell.
- `airtight-box --sudo-session NAME` (experimental) opens your user in the
  original box with temporary passwordless `sudo`, for setup scripts that
  expect it. It requires a stopped box, runs a security preflight, and removes
  the sudoers rule and stops the box when you exit. Do not run agents or other
  sessions in the box at the same time.

## Shell

A new home starts with the distribution's startup files from `/etc/skel`
(`.bashrc`, `.profile` or `.bash_profile`, `.bash_logout`), as `useradd -m`
would give it. The script then appends guarded blocks, each once:

| Where | What |
| --- | --- |
| `.bashrc`, *airtight-box shell* | History: 10000 entries, no duplicates, timestamps, appended after every command (a stopped box loses nothing); `alias j=just` and TAB completion for `just` and `j` |
| `.bashrc`, *airtight-box bashrc.d* | Sources `~/.bashrc.d/*`, unless the distribution's `.bashrc` already does (Fedora) |
| `~/.bashrc.d/ls-aliases.sh` | `ls --color=auto`, `ll`, `la`, `l` |
| `.bashrc` and the login file, *airtight-box prompt* | 🔒 at the start of the prompt in a box, so you can tell it from a distrobox (📦) or the host at a glance. A `--sudo-session` shows 🔓 |
| `.bashrc` and the login file, *podman-isolated wayland* | Restores the Wayland variables when a terminal integration passes your host's values, or a login shell clears them |

The blocks are never rewritten: edit them freely, or delete one and run
`--setup-shell` to get it back. For boxes created with an older version, add
the new blocks with:

```bash
airtight-box --setup-shell NAME
```

It also puts the distribution's defaults back in a `.bashrc` that older
versions created with only their own blocks, and replaces the old 📦 prompt
with 🔒. The development user name and `/etc/hosts` are fixed at creation:
recreate the box to get the user named after it and the new hosts file.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `Failed to open display` in a box shell | Run `airtight-box --setup-shell NAME` once. Check `env \| grep WAYLAND` and `airtight-box --gui-status NAME` |
| GUI apps stop connecting after logout/login | The box still holds the old session's socket: `airtight-box --restart NAME` |
| `The podman_isolated.process SELinux domain is not installed` | Install the policy (see above) |
| A GUI app fails with SELinux denials | Learning phase, then `--selinux-learn` |
| The emulator or Gradle dies after a few minutes | Memory or pids limit: recreate with `--pids 4096 --memory 16g`, check `journalctl -k \| grep -i oom` |
| `unable to resolve host NAME`, Java `UnknownHostException` | A box created by an older version: `/etc/hosts` lacks the hostname. Recreate the box |
| `The box name is also the development user's name` | Use a lowercase name (letters, digits, `-`, `_`), as for any Linux user |
| `The image already has an account named NAME` | The box would reuse a system account's name (`daemon`, `users`, ...): choose another box name |

## Compatibility

`airtight-box` was previously `podman-isolated.sh`. Boxes created with the old
name keep working: container labels (`io.podman-isolated.*`), SELinux names
(`podman_isolated.*`), `~/.podman-isolated-gui` and the Wayland shell marker
did not change. Boxes created before homes moved to `~/airtight-home` keep
their `~/podman-home/NAME` home and their user name; new boxes use
`~/airtight-home`, `~/airtight-mounts` (SSHFS) and a user named after the
box. Two things you
may want to do after switching:

- Run `airtight-box --install-completion`. Completion files installed by the
  old name stay in `~/.local/share/bash-completion/completions/` and can be
  deleted.
- Local SELinux rules are read from `~/.config/airtight-box/selinux-local.cil`.
  If only the old `~/.config/podman-isolated/selinux-local.cil` exists, it is
  still used.

## License

Copyright (C) 2026 Paolo Santucci.

airtight-box is free software, released under the
[GNU General Public License version 3](LICENSE) (`GPL-3.0-only`).
