# stowah

[![CI](https://github.com/defrostediceman/stowah/actions/workflows/ci.yaml/badge.svg?branch=main)](https://github.com/defrostediceman/stowah/actions/workflows/ci.yaml)
[![Release](https://img.shields.io/github/v/release/defrostediceman/stowah)](https://github.com/defrostediceman/stowah/releases)
[![License](https://img.shields.io/github/license/defrostediceman/stowah)](LICENSE)

A simple bash utility that keeps the software on one Linux machine in step with one config file.

You list what the machine should have: containers, systemd extensions, Homebrew packages, Flatpaks. Once a day stowah
fetches what is new, checks it and puts it in place.

It is made for image-based Linux such as Fedora bootc, where `/usr` is read-only and software has to live in `/var`.

| Kind | Fetched with | Goes to |
|---|---|---|
| `container` | Podman, or a copy embedded in the OS image | a user's Podman storage |
| `confext` | skopeo, from any OCI registry, public or private | `/var/lib/confexts`, merged into `/etc` |
| `sysext` | the same, or systemd-sysupdate | `/var/lib/extensions`, merged into `/usr` |
| `brew` | Homebrew, from a Brewfile | Homebrew's prefix |
| `flatpak` | Flatpak, from Flathub or another remote, or a bundle on a GitHub release | every user's apps (`--system`) |

## What to expect

- **It is young.** It started in December 2026 and runs on a couple of home machines. Settings can still change before 1.0.
- **Only Fedora 45 bootc is tested.** It should work on other image-based systems, such as Fedora CoreOS, but nobody has
  tried yet.
- **It looks after the machine it runs on, and no other.** There is no server, no web page and nothing running in between:
  a script, a config file and a timer.
- **It never removes what you take out of the config.** That is yours to delete.

## Use

```toml
# /etc/stowah/config.toml
[container.web]
image = "docker.io/library/nginx:stable"
user = "core"

[confext.myhost]
image = "ghcr.io/me/confext-myhost:main"
key = "/usr/share/pki/me.pub"
check = "systemctl is-active sshd"

[brew.cli]
file = "/usr/share/me/Brewfile"
user = "core"

[flatpak.disks]
app = "org.gnome.DiskUtility"
```

```sh
stowah sync                     # fetch & apply everything; safe to run again
stowah sync container.web       # one item
stowah status
stowah rollback confext.myhost  # the previous version, until a newer one is published
stowah check                    # check the config & change nothing
stowah embed                    # while building an OS image: include the listed containers
stowah fetch --kernel K         # put kernel-bound sysexts in place for kernel K, to merge when it boots
                                # (--trust-root DIR: checked as the OS at DIR, such as a staged one, would)
```

`stowah.timer` runs `stowah sync` daily. One item failing does not stop the others, and the run then exits 1. The service then tries again, three times at most.

`stowah sync` does confexts first, then the rest in the order the config lists them. A confext can ship the config
itself: if merging one changes it, the rest of the run is done as the new config says. A confext the new config adds
waits for the next run.

## Install

Needs bash, coreutils, findutils, util-linux, jq, skopeo and systemd, then Podman, Homebrew or Flatpak if you list those kinds,
and curl for Flatpak bundles from GitHub.
On Fedora, `systemd-dissect` is in `systemd-container`.

stowah belongs in the OS image: `/usr` is read-only on the running machine. Where you build the image, take `stowah` and
its two units from the latest [release](https://github.com/defrostediceman/stowah/releases), or clone this repository and
run `just install` as root.

Then `systemctl enable stowah.service stowah.timer`: the service also runs at boot, which puts newly embedded containers
in place after an OS update.

## Config

`/etc/stowah/config.toml`, or else `/usr/lib/stowah/stowah.toml`. It is TOML, but only `[kind.name]` tables holding one-line
strings without escapes, `true` and `false`. Anything else is an error, and so is a setting stowah does not know.

| Setting | Kinds | |
|---|---|---|
| `image` | container, confext, sysext | Full reference, with the registry |
| `user` | container, brew | Who it is for. Containers default to root; Homebrew needs a user |
| `unit` | container | The service that runs it, restarted when the image changes: the user's own, or the system's for root |
| `key` | confext, sysext | Full path of the sigstore public key that signed the image. Required with `image` |
| `check` | confext, sysext | A shell command that must succeed after the merge |
| `sysupdate` | sysext | Instead of `image` and `key`: a systemd-sysupdate component that installs an extension of this name |
| `kernel` | sysext | `true`: one image for each kernel, such as kernel modules. See [Kernel-bound sysexts](#kernel-bound-sysexts) |
| `file` | brew | Full path of the Brewfile |
| `upgrade` | brew | `true` also upgrades every other installed package |
| `app` | flatpak | The application ID, such as `org.gnome.DiskUtility`. Each sync installs it or updates it |
| `remote` | flatpak | The remote it comes from, `flathub` by default, which is added if it is not there |
| `url` | flatpak | The `.flatpakrepo` address to add another remote from |
| `github` | flatpak | `owner/repo`: install a bundle from its releases instead. See [Flatpak bundles from GitHub](#flatpak-bundles-from-github) |
| `tag` | flatpak | With `github`, the release to take, rather than the latest |
| `asset` | flatpak | With `github`, the pattern that picks the bundle among the release's files, `*.flatpak` by default; `{arch}` is the machine's Flatpak architecture (no other braces) |
| `sha256` | flatpak | With `github`, the bundle's sha256 |

A container for a user other than root needs that user to have a session or lingering (`loginctl enable-linger`).
Container images are checked by the machine's own `/etc/containers/policy.json`.

## Flatpak bundles from GitHub

Some apps are not on any remote, only a `.flatpak` file on a project's GitHub releases:

```toml
[flatpak.someapp]
app = "org.example.App"
github = "owner/repo"
asset = "*.{arch}.flatpak"
```

Each sync asks GitHub's API for the latest release (`/releases/latest`, which skips pre-releases), or the one `tag` names,
and picks the single file that `asset` matches: more than one, or none, fails the item. It is downloaded only when that
file is not the one installed last, which `/var/lib/stowah/flatpak/NAME` keeps (release, file, GitHub's id for it and
the commit installed), or `app` is no longer at that commit. So the timer asks the API once a run, and downloads a bundle once a release.

The bundle is installed only if it matches every checksum there is for it, and there must be one:

- `sha256` in the config;
- a checksum file on the same release, `SHA256SUMS`, `checksums.txt` and the like (`HASH  FILE` lines), or `FILE.sha256`;
- GitHub's own sha256 of the file, which its API gives for files uploaded since mid-2025.

The last two come from the same release as the file, so they catch a broken or swapped download, not a release someone
replaced: only `sha256` pins the bundle itself.

Nothing in the download is run: flatpak alone reads it (`flatpak install --system --noninteractive --reinstall --bundle`).
Its runtime comes from a remote that has it: `remote`, Flathub unless set, is added first if it is not there. A bundle
may also name a remote of its own for its runtime, which flatpak adds, and an origin it is updated from: a `flatpak
update` from that origin is put back to the checked bundle at the next sync. It is downloaded over
https only, redirects included, into a directory under `/var/lib/stowah` that is removed after.

The API allows 60 requests an hour without a login. With more items or machines behind one address, give it a token,
read-only and expiring: `GITHUB_TOKEN` in stowah's environment, or a credential `stowah.service` imports, sealed as for a
[private registry](#private-registries) with `--name=stowah.github` into `/etc/credstore.encrypted/stowah.github`. It goes
to the API alone, not to downloads.

As with apps from a remote, taking an item out of the config leaves the app installed: `flatpak uninstall --system APP`.

## Extensions

The image is an OCI artifact holding one file, a disk image with `extension-release.NAME` inside, where `NAME` is the
item's name:

```sh
podman artifact add ghcr.io/me/confext-myhost:main myhost.raw
podman artifact push ghcr.io/me/confext-myhost:main
skopeo copy --sign-by-sigstore-private-key me.private \
    docker://ghcr.io/me/confext-myhost:main docker://ghcr.io/me/confext-myhost:main
```

Skopeo only writes the signature if `registries.d` has `use-sigstore-attachments: true` for that registry.

An extension can replace any file in `/etc` or `/usr`, so a new version is kept only if:

- its signature matches `key`. There is no setting to skip that;
- it mounts under the machine's image policy (`ImagePolicy=` in `sysext.conf` or `confext.conf`, or else systemd's
  default): one the policy refuses, such as an image signed for a certificate the machine does not trust, would stop
  every image of its kind from merging at the next boot. What decides that is the merge in the initramfs, so only the
  certificates it will see count: those in `/usr/lib/verity.d`, and in `/etc/verity.d` on the disk
  ([more](#your-own-extensions-on-somebody-elses-image)). One in `/run/verity.d`, or only in the writable layer of a
  merged confext, would let the image merge now but not at the next boot;
- on a machine with SELinux, every file in it has a label this machine's policy knows. Without labels a confext can
  block every login; a label it does not know (built for a newer base) is refused the same way;
- systemd reports it merged, since `systemd-confext refresh` exits 0 even when it leaves an image out;
- `/etc` is still writable, if it was before;
- stowah can still read `/etc/stowah/config.toml`, if there is one. A confext whose config uses a setting that only a
  newer stowah knows goes in once the machine has that stowah;
- `check` succeeds within five minutes.

Until then it is merged from `/run`, which a reboot clears, so a crash or power cut comes back up on the version before.
`check` may also load the new settings, with `networkctl reload` for example. A version that fails goes back at once, and
`check` then runs again, to load the old ones. If that fails too, the next runs fail until it succeeds. One that failed
`check`, or that you rolled back, is held back until a newer one is published or you name it: `stowah sync confext.myhost`.
`status` shows it. Any other failure is tried again on the next run.

The registry decides which version is the newest: if its tag is moved back to an older image that was signed with the same
key, stowah installs that one.

Each sync also checks the version in place again, as the certificates or the policy may have changed. If the next start
would refuse it, stowah says so, fails the run and shows it in `status`, but leaves it in place: a confext may hold
the machine's network or sign-in. Fix it before a restart, which would merge no extension of its kind: trust its
certificate again, publish a version that passes, or remove the item and its link. Until then systemd may refuse
updates of the others of its kind too; they are tried again on the next run.

With `sysupdate`, systemd-sysupdate does the fetching, verifying and cleaning up. On a machine that sets an image
policy, stowah then mounts every image in `/var/lib/extensions` (or `/var/lib/confexts`, and in `NAME.raw.v` directories
there), whatever its name, under that policy, as above, until the policy has taken it, and takes out one the policy
refuses. What it took is kept in `/var/lib/stowah/sysext.approved` (or `confext.approved`) while the policy and the
certificates that count stay the same, so an image a failed run left unchecked is checked by the next.
Which files are the component's it asks systemd-sysupdate (`list --offline`, systemd 257 or later: an older one stops
the run, as stowah cannot tell), before and after the update; if it cannot tell after the update, it still checks,
deletes nothing and fails the run. A `CurrentSymlink=` goes
back to the image it pointed at, as it was written, if that is still there and the policy takes it, and the new image is
deleted; otherwise the link is removed and the new image kept. A plain file of the component is deleted if an older one
of the component, which the policy takes, is still there; otherwise it is kept, so it is not downloaded again each run,
but then every image of its kind fails to merge until a newer one replaces it. Set `InstancesMax=2` or more so an older
one is there. A refused image, or link to one, that is not the component's is left where it is, and said so. On a machine with no image
policy nothing is checked, as before. Let stowah alone run its components: `systemd-sysupdate.timer` updating them
too would put an image in place that nothing checks. Stowah makes sure the extension is merged and runs `check`: it does
not look at labels, go back or roll back.

### Your own extensions on somebody else's image

An image that merges only signed extensions trusts its maker's certificate. To add your own, put it in `/etc/verity.d`:
a regular file named `*.crt`, in a folder that, like the file, is root's and writable by root alone.

```sh
sudo install -Dm 644 my.crt /etc/verity.d/my.crt
```

While a confext is merged (`findmnt /etc` shows an overlay named `confext`), that would only reach the writable layer
over `/etc`, which the next start does not read in time. Then write to the disk's `/etc`, under it:

```sh
sudo unshare -m sh -c 'umount -l /etc && install -Dm 644 my.crt /etc/verity.d/my.crt && restorecon -R /etc/verity.d'
```

- **What it means:** whoever has that certificate's key can replace any file in `/etc` and `/usr` of this machine, as long
  as the item's `key` matches too. Only root can add one.
- **For a confext** the certificates in `/usr/lib/verity.d` and the disk's `/etc/verity.d` count. Sysexts merge after
  confexts, so **for a sysext** one in `/etc/verity.d` must also be in the merged `/etc`, and the same file there: one that
  a confext brings, replaces or hides does not count. If there are confexts but none is merged, none in `/etc` does.
- As for systemd, a file in `/etc/verity.d` comes before the one of its name in `/usr/lib/verity.d`, even if it is no
  certificate: give yours a name of its own.
- An `/etc` that is another overlay or a tmpfs may be gone at the next start, so nothing in it counts.
- If one in `/etc` is left out only as the next start may not have it (no confext is merged, or `/etc` is such an overlay),
  nothing new is let in by it, but what is in place is not taken for refused: it stays, and the run fails.
- **When none fits,** stowah says so, and names what in `/etc/verity.d` does not count because of its owner or mode. The
  lines of systemd before it may say `Device or resource busy`: that is how a kernel built without
  `CONFIG_DM_VERITY_VERIFY_ROOTHASH_SIG` shows it. Nothing is in use, and stowah takes it for the refusal it is.
- **To take it back,** first remove what is signed for it: the items from the config, and their links in
  `/var/lib/confexts` and `/var/lib/extensions`. One left there stops every extension of its kind at the next start. Then
  remove the file, with the same command and `rm /etc/verity.d/my.crt` in place of `install` and `restorecon`, and restart.

### Kernel-bound sysexts

A sysext of kernel modules fits one kernel. With `kernel = true`, the tag of `image` (and only the tag) holds
`{kernel}`, which stowah replaces with a kernel's version (`uname -r`), and the extension is `NAME-K` for kernel `K`:
the image holds `usr/lib/extension-release.d/extension-release.NAME-K` saying `SYSEXT_LEVEL=K` (and the host's `ID`, not
`_any`, which systemd takes as fitting every level), and is linked as `/var/lib/extensions/NAME-K.raw`, with versions
of its own in `/var/lib/stowah/sysext/NAME-K`. So no other sysext may be named `NAME-` anything. `K` must be what a tag
and a `SYSEXT_LEVEL` can hold, 0-9, a-z, `.`, `_` and `-`: on a kernel such as Debian's `6.12.48+deb13-amd64` the
kernel-bound items fail and the rest work. The OS image's `os-release` must say `SYSEXT_LEVEL=` its kernel's version,
so that systemd merges only the running kernel's image and leaves the others out, as not for this host.

```toml
[sysext.nvidia]
image = "ghcr.io/me/nvidia:{kernel}"
key = "/usr/share/pki/me.pub"
kernel = true
```

`stowah sync` and the timer act on the running kernel's, as on any sysext: merged, checked and rolled back. Before
rebooting into a new kernel, `stowah fetch --kernel K` downloads its image, checks its signature, the image policy and
its `SYSEXT_LEVEL`, and links it, but merges nothing and runs no `check`, so the new kernel boots with its modules. It
fails if there is no image for `K` or a check fails, does nothing if the link is already current, and waits up to 5
minutes for a run in progress; for the running kernel it is `sync`. With no item named it does every kernel-bound one.
A version put in place this way does not get its `check` after the reboot either, as `sync` finds it merged.

systemd-sysext dissects every image linked in `/var/lib/extensions` under the machine's image policy and
certificates, whatever its level, before it leaves those for other kernels out, and one it refuses stops the
whole merge. So an image is linked only if this machine takes it, and with `--trust-root DIR`, such as the staged
deployment's root mounted read-only, only if the OS at `DIR` takes it too: its policy from `DIR`'s `sysext.conf`, and,
in a mount namespace of its own, the certificates in `DIR/usr/lib/verity.d` and `DIR/etc/verity.d` in place of this
machine's. One of your own in this machine's `/etc/verity.d` counts there only if `DIR/etc` has it too. The
images kept for the running and other kernels are checked against `DIR` as well, as its boot dissects them too.
Otherwise `fetch` fails, so the update can be held, and says to roll the trust first. `DIR`, its `usr/lib/verity.d`
and `etc/systemd` must be root's and writable by root alone, the certificates must be its own (no links leading out),
and this machine's image policy must be set in the OS image (`/usr/lib/systemd/sysext.conf.d`), not in `/etc`, as
`DIR/etc` is the new OS's as shipped. Every `sync` checks the images kept for other kernels again under this
machine's policy and unlinks one it refuses, which `status` then shows. The mounts are pinned to the root hash the
image's signature signs.

Rotating the key that signs extensions: first ship an OS release that trusts both the old and the new certificate,
then sign with the new key, then drop the old certificate in a later release. A machine never trusts only the new one
while it still has images signed with the old.

stowah keeps the running kernel's, the one it is fetching, and those of every kernel the boot loader can start (read
with `bootctl` from each UKI, or from each entry's `vmlinuz-VERSION`), so a staged deployment's and a rollback's, and
removes the links and versions of any other. If the boot loader's kernels cannot be read, it keeps the two fetched last
of the others instead. `stowah status`
shows a line for each kernel.

### Keeping /etc writable

A merged confext makes `/etc` read-only unless systemd is told otherwise (systemd 262):

```ini
# /etc/systemd/confext.conf.d/60-mutable.conf, or the same under /usr/lib
[ConfExt]
Mutable=yes
```

Changes made to `/etc` while merged then live in `/var/lib/extensions.mutable/etc`. `Mutable=ephemeral` also keeps it
writable, but drops every change, new users and passwords included, at each update and reboot.

## Private registries

`stowah.service` imports a credential named `stowah.registry`, a login file as Podman writes them, & uses it for root's
downloads. Seal it on the machine itself, so it is in no repository & no image, & only that machine's TPM opens it:

```
read -rs TOKEN; printf '{"auths":{"ghcr.io":{"auth":"%s"}}}' "$(printf '%s:%s' "$USER" "$TOKEN" | base64 -w0)" |
    run0 systemd-creds encrypt --with-key=tpm2 --tpm2-pcrs=7 --name=stowah.registry - /etc/credstore.encrypted/stowah.registry
unset TOKEN
```

`--tpm2-pcrs=7` also binds it to the Secure Boot state, so another OS booted on the machine cannot open it; a change to
the Secure Boot keys or the forbidden list (a firmware update can bring one) means sealing it again. Use a token that can
only read packages, & that expires. `REGISTRY_AUTH_FILE` set in the service's environment takes precedence.

Only the service has that login. So a plain `stowah sync`, by anyone, starts `stowah.service` & shows its log; with
items or `-c` it runs where it is, as do `fetch` & `rollback`, which need root (`run0 stowah ...`).
It is not passed to other users' Podman, which uses that user's own login.

## Upgrading

The old config place, `/etc/stowah.toml`, is no longer read: move it to `/etc/stowah/config.toml`.

## Working on stowah

You need `git`, `podman` and `just`. Everything else runs in containers: the first `just test` downloads about 1.5 GB, and
is silent while it does.

| Command | What it does |
|---|---|
| `just hooks` | once, after cloning: runs `just lint` before every commit (`git commit --no-verify` skips it) |
| `just lint` | finds mistakes in the scripts, the recipes, the workflows and the links between pages |
| `just fmt` | puts the scripts and the layout of the justfiles in the one format. The shell in a recipe is to change by hand |
| `just test` | the fast tests, with every outside program faked |
| `just test-system` | the slow ones: real signatures, a registry and systemd. Needs sudo |
| `just check` | `lint`, `test` and `test-system`: what a pull request must pass |

- **The tests are recipes, too:** [tests/unit.just](tests/unit.just) has those of `just test` and [tests/system.just](tests/system.just)
  those of `just test-system`, one recipe for each topic. `just --list unit` lists them. They run together, as one script, from top
  to bottom; alone, `just unit::brew` only prints itself.
- **A test failed?** It prints what it was checking, the file and line of the test, and what stowah said. Search `stowah` for that
  message.
- **To add a feature,** add its test first, to the recipe of its topic: each one is a line or two, and says in plain words what
  stowah should do.
- **Releases make themselves** when a pull request is merged ([tag.yaml](.github/workflows/tag.yaml)). Its title decides:
  `fix:` makes a patch release, `feat:` a minor one, anything else none.
- **Versions are pinned** in [lint/Containerfile](lint/Containerfile) and [tests/Containerfile](tests/Containerfile).
  Renovate opens a pull request when there is a newer one.

## License

Apache-2.0
