# The fast tests, without root, network or real services: every outside program is faked.

# A recipe here only prints itself: `just test` runs them all, from top to bottom, as one script, & each finds what those above it
# left. `join-tests`, in ../justfile, writes that script as it runs. It takes every recipe here but those with a _, so a new one needs
# only its place. sed leaves out the empty lines that just puts before it, & without [script] it prints itself too.
set script-interpreter := ["sed", "/./,$!d"]
set shell := ["printf", "%s\n"]
set default-list

# What all of them use
[script]
_helpers:
    # shellcheck disable=SC2016 # the fakes below are written out, not expanded
    set -uo pipefail
    stowah=$PWD/stowah tmp=$(mktemp -d) pass=0 fail=0
    trap 'rm -rf "$tmp"' EXIT
    mkdir "$tmp/bin" && : > "$tmp/out"
    export PATH="$tmp/bin:$PATH" LOG="$tmp/log" ME
    ME=$(id -un)

    ok() { if [[ $2 == "$3" ]]; then pass=$((pass + 1)); else
        fail=$((fail + 1))
        printf 'FAIL %s (tests/unit.just:%s)\n  want: %s\n  got:  %s\n' "$1" $((BASH_LINENO[0] - off)) "$2" "$3"
        sed 's/^/  stowah said: /' "$tmp/out"
    fi; }
    fake() { printf '#!/usr/bin/env bash\necho "%s $*" >> "$LOG"\n%s\n' "$1" "$2" > "$tmp/bin/$1" && chmod +x "$tmp/bin/$1"; }
    fresh() {
        rm -rf "${tmp:?}/root" && mkdir -p "$tmp/root/etc/stowah" && : > "$LOG"
        export STOWAH_ROOT="$tmp/root"
    }
    config() { cat > "$tmp/root/etc/stowah/config.toml"; }
    # the boot loader's kernels: none unless ESP is set, each UKI there a file holding its kernel's version
    fake bootctl 'case $1 in --print-esp-path) [[ -n ${ESP:-} ]] && echo "$ESP" || exit 1 ;; kernel-inspect) echo "    Version: $(< "$2")" ;; *) exit 1 ;; esac'
    run() {
        "$stowah" "$@" > "$tmp/out" 2>&1
        echo $?
    }

# What stowah accepts as config means the same to a real TOML parser
[script]
config:
    fresh
    tricky=$'# comment\n[container.web] # trailing\n  image = "docker.io/library/nginx:stable"   # why\n\tuser=\'root\'\r\n[confext.a-b_1]\nimage="ghcr.io/me/x@sha256:'$(printf '%064d' 1)$'"\nkey = "/k.pub"\ncheck = "test \'#\' = \'#\'"\n[brew.b]\nfile = "/B"\nuser = "me"\nupgrade = true'
    printf '%s' "$tricky" > "$tmp/tricky.toml"
    for f in examples/stowah.toml "$tmp/tricky.toml"; do
        cp "$f" "$tmp/c.toml" || exit 1
        ok "same as tomllib" "$(python3 -c '
    import sys, tomllib
    for k, items in tomllib.load(open(sys.argv[1], "rb")).items():
        for n, s in items.items():
            for key, v in s.items(): print(f"{k}.{n}.{key}={str(v).lower() if isinstance(v, bool) else v}")
    ' "$tmp/c.toml" | LC_ALL=C sort)" "$(LC_ALL=C "$stowah" check -c "$tmp/c.toml" 2>&1)"
    done
    C='[container.x]\nimage="docker.io/a/b"\n'
    while IFS= read -r bad; do
        printf '%b' "$bad" > "$tmp/c.toml"
        ok "refused: $bad" 1 "$(run check -c "$tmp/c.toml")"
    done << BAD
    image = "a/b"
    [thing.x]
    [container]
    [container.x]
    [container.x.y]
    [[container.x]]
    [container.x
    [container.../etc]
    $C$C
    ${C}image="docker.io/a/c"
    ${C}imgae="x"
    ${C}user="a" b
    ${C}user="a\\\\\\\\nb"
    ${C}user=me
    ${C}user="me
    ${C}user=["me"]
    [container.x]\nimage="nginx"
    [container.x]\nimage="docker.io/a/b\\\\",\\\\"c"
    [container.x]\nimage="-x.io/a"
    [container.x]\nimage="docker.io/a/b"\nunit="--now"
    [confext.x]\nimage="ghcr.io/a/b"
    [confext.x]\nimage="ghcr.io/a/b"\nkey="relative.pub"
    [confext.x]\nimage="ghcr.io/a/b"\nkey="/a\\'b"
    [sysext.x]\nsysupdate="a"\nkey="/k"
    [sysext.x]\nsysupdate="--root=/"
    [confext.x]\nsysupdate="a"
    [sysext.x]\nimage="ghcr.io/a/b:c@sha256:$(printf %064d 1)"\nkey="/k"
    [brew.x]\nfile="/B"
    [brew.x]\nfile="/B"\nuser="root"
    [brew.x]\nfile="/B"\nuser="me"\nupgrade="maybe"
    BAD
    ok "no config" 1 "$(run check -c /nonexistent)"
    ok "bad option" 2 "$(run check -z)"
    ok "unknown command" 2 "$(run frobnicate)"

# Containers: pulled or copied from the image, restarted, & the old copy removed
[script]
containers:
    fake podman 'case "$1 $2" in
    "image inspect") case $4 in *Id*) cat "$STOWAH_ROOT/id" 2>/dev/null ;; *Digest*) cat "$STOWAH_ROOT/digest" 2>/dev/null ;; *RepoTags*) echo "${TAGS:-0}" ;; esac ;;
    "pull "*) if [[ -n ${PULL_FAILS:-} ]]; then [[ $* == *newer* && -e $STOWAH_ROOT/id ]]; exit; fi; echo "${NEW:-new}" > "$STOWAH_ROOT/id" ;; esac'
    fake skopeo 'echo "${NEW:-new}" > "$STOWAH_ROOT/id"'
    web() { printf '[container.web]\nimage = "docker.io/a/web:1"\nuser = "%s"\n' "$ME" | config; }
    did() { grep -c "^$1" "$LOG"; }
    fresh
    web
    ok "pull" 0 "$(run sync)"
    ok "pull reports errors even with a copy present" 1 "$(did 'podman pull -q --policy=always docker.io/a/web:1')"
    fresh
    web
    echo old > "$tmp/root/id"
    run sync > /dev/null
    ok "removes the copy it replaced" 1 "$(did 'podman rmi old')"
    fresh
    web
    echo old > "$tmp/root/id"
    TAGS=1 run sync > /dev/null
    ok "keeps an old copy with another name" 0 "$(did 'podman rmi')"
    fresh
    web
    echo new > "$tmp/root/id"
    run sync > /dev/null
    ok "unchanged removes nothing" 0 "$(did 'podman rmi')"
    fake systemctl 'exit "${RESTART_RC:-0}"'
    fresh
    web
    echo 'unit = "web.service"' >> "$tmp/root/etc/stowah/config.toml"
    echo old > "$tmp/root/id"
    run sync > /dev/null
    ok "restarts its unit, then removes the old copy" "systemctl --user restart web.service podman rmi old" "$(grep -E '^(systemctl|podman rmi)' "$LOG" | xargs)"
    : > "$LOG"
    run sync > /dev/null
    ok "unchanged restarts nothing" 0 "$(did systemctl)"
    echo old > "$tmp/root/id"
    ok "restart failed" 1 "$(RESTART_RC=1 run sync)"
    ok "same image retries the restart" "0 2" "$(run sync) $(did systemctl)"
    ok "success clears the retry" "0 2" "$(run sync) $(did systemctl)"
    fresh
    web
    echo 'unit = "web.service"' >> "$tmp/root/etc/stowah/config.toml"
    echo new > "$tmp/root/id"
    ok "here before there was a record of restarts: not restarted" "0 0" "$(run sync) $(did systemctl)"
    echo newer > "$tmp/root/id"
    ok "pulled by hand, or by a run that was then killed: restarted, once" "0 0 1" "$(NEW=newer run sync) $(NEW=newer run sync) $(did systemctl)"
    rm "$tmp/root/var/lib/stowah/container.web.up"
    echo "$ME web.service newer" > "$tmp/root/var/lib/stowah/container.web.restart"
    : > "$LOG"
    ok "a restart that an older stowah still had to do" "0 0 1" "$(NEW=newer run sync) $(NEW=newer run sync) $(did systemctl)"
    fresh
    for i in one two; do printf '[container.%s]\nimage = "docker.io/a/web:1"\nuser = "%s"\nunit = "%s.service"\n' $i "$ME" $i; done | config
    run sync > /dev/null
    : > "$LOG"
    NEW=newer run sync > /dev/null
    ok "two with one image: each is restarted, once" "1 1" "$(did 'systemctl .*one.service') $(did 'systemctl .*two.service')"
    : > "$LOG"
    fresh
    web
    e=$tmp/root/usr/lib/stowah/container/web
    mkdir -p "$e"
    echo '{}' > "$e/manifest.json"
    ok "no embedded reference: pull" "0 1" "$(run sync) $(did 'podman pull')"
    ok "embed records the reference" "0 docker.io/a/web:1" "$(run embed) $(cat "$e/reference")"
    : > "$LOG"
    run sync > /dev/null
    ok "embedded: copied, not pulled" "1 0" "$(did "skopeo copy -q --preserve-digests dir:$e containers-storage:docker.io/a/web:1") $(did 'podman pull')"
    : > "$LOG"
    echo "sha256:$(sha256sum < "$e/manifest.json" | cut -d' ' -f1)" > "$tmp/root/digest"
    run sync > /dev/null
    ok "embedded: same digest is left alone" 0 "$(did 'skopeo copy')"
    sed -i 's/web:1/web:2/' "$tmp/root/etc/stowah/config.toml"
    ok "changed reference: pull the configured image" "0 1" "$(run sync) $(did 'podman pull .*docker.io/a/web:2')"
    fresh
    {
        printf '[container.one]\nimage = "docker.io/a/1"\nuser = "%s"\n' "$ME"
        printf '[brew.b]\nfile = "/nonexistent"\nuser = "%s"\n' "$ME"
        printf '[container.two]\nimage = "docker.io/a/2"\nuser = "%s"\n' "$ME"
    } | config
    ok "one failure fails the run" 1 "$(run sync)"
    ok "but not the items after it" 2 "$(did 'podman pull')"
    ok "one item alone" "0 1" "$(
        : > "$LOG"
        run sync container.two
    ) $(did 'podman pull')"
    ok "unlisted item" 1 "$(run sync container.three)"
    fresh
    web
    ok "a failed pull fails" 1 "$(PULL_FAILS=1 run sync)"
    echo old > "$tmp/root/id"
    ok "with an old copy too" 1 "$(PULL_FAILS=1 run sync)"
    fresh
    web
    mkdir -p "$tmp/root/var/lib/stowah"
    (
        flock 9
        run sync > "$tmp/rc"
    ) 9> "$tmp/root/var/lib/stowah/sync.lock"
    ok "two at once" 1 "$(cat "$tmp/rc")"
    ok "only root can open the lock, & so hold it" 600 "$(rm "$tmp/root/var/lib/stowah/sync.lock" && run sync > /dev/null && stat -c %a "$tmp/root/var/lib/stowah/sync.lock")"

# Flatpak
[script]
flatpak:
    fresh
    fake flatpak 'case $1 in remotes) printf "%s\n" ${REMOTES:-fedora}; exit "${REMOTES_RC:-0}" ;; install) exit "${FLATPAK_RC:-0}" ;; esac'
    printf '[flatpak.disks]\napp = "org.gnome.DiskUtility"\n' | config
    ok "flatpak: Flathub added, the app installed or updated" "0 1 1" "$(run sync) $(did 'flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo') $(did 'flatpak install --system --noninteractive --or-update flathub org.gnome.DiskUtility')"
    : > "$LOG"
    ok "flatpak: a remote already there is not added again" "0 0" "$(REMOTES=flathub run sync) $(did 'flatpak remote-add')"
    ok "flatpak: nor when it is the first of a very long list" "0 0" "$(REMOTES="flathub $(seq 20000)" run sync) $(did 'flatpak remote-add')"
    ok "flatpak: says so if the remotes cannot be listed" "1 1" "$(REMOTES_RC=1 run sync) $(grep -c 'cannot list its remotes' "$tmp/out")"
    ok "flatpak: a failed install fails" 1 "$(REMOTES=flathub FLATPAK_RC=1 run sync)"
    printf '[flatpak.x]\napp = "org.example.X"\nremote = "mine"\n' | config
    ok "flatpak: another remote that is not there, without url: fails" 1 "$(run sync)"
    for bad in 'app = "DiskUtility"' 'app = "org.gnome"' 'app = "org.gnome.Disk Utility"' 'app = "o.g.D"\nremote = "a b"' 'app = "o.g.D"\nurl = "http://x"'; do
        printf '[flatpak.x]\n%b\n' "$bad" > "$tmp/c.toml"
        ok "flatpak refused: $bad" 1 "$(run check -c "$tmp/c.toml")"
    done

# Flatpak bundles from GitHub releases
[script]
bundles:
    # curl serves $WWW/HOST/PATH; flatpak "installs" a bundle by noting it in $STOWAH_ROOT/installed
    fake curl 'out=/dev/stdout; while [[ $# -gt 0 ]]; do case $1 in -o) out=$2 && shift ;; @-) cat > "$WWW/header" ;; https://*) u=$1 ;; esac; shift; done
    f=$WWW/${u#https://}; [[ -f $f ]] || exit 22; cat "$f" > "$out"'
    fake flatpak 'case $1 in remotes) echo flathub ;; --default-arch) echo x86_64 ;; info) cat "$STOWAH_ROOT/installed" 2> /dev/null ;;
    install) [[ -z ${FLATPAK_RC:-} ]] || exit "$FLATPAK_RC"; [[ $* != *--bundle* ]] || cp "${@: -1}" "$STOWAH_ROOT/installed" ;; esac'
    export WWW=$tmp/www
    d=github.com/o/r/releases/download
    api=$WWW/api.github.com/repos/o/r/releases
    # release TAG ID DIGEST [EXTRA-ASSET-NAME...]: a release whose assets are an x86_64 & an aarch64 bundle, & any others
    release() {
        local tag=$1 id=$2 digest=$3 a assets
        shift 3
        mkdir -p "$api/tags" "$WWW/$d/$tag"
        echo "bundle $tag" > "$WWW/$d/$tag/app.x86_64.flatpak"
        echo "arm $tag" > "$WWW/$d/$tag/app.aarch64.flatpak"
        assets=$(printf '{"name":"app.x86_64.flatpak","id":%s,"browser_download_url":"https://%s/%s/app.x86_64.flatpak","digest":%s}' "$id" "$d" "$tag" "$digest")
        assets+=$(printf ',{"name":"app.aarch64.flatpak","id":9,"browser_download_url":"https://%s/%s/app.aarch64.flatpak"}' "$d" "$tag")
        for a; do assets+=$(printf ',{"name":"%s","id":8,"browser_download_url":"https://%s/%s/%s"}' "$a" "$d" "$tag" "$a"); done
        printf '{"tag_name":"%s","assets":[%s]}' "$tag" "$assets" | tee "$api/latest" > "$api/tags/$tag"
    }
    sum() { sha256sum "$WWW/$d/$1/app.x86_64.flatpak" | cut -d' ' -f1; }
    app() { printf '[flatpak.app]\napp = "org.example.App"\ngithub = "o/r"\nasset = "app.{arch}.flatpak"\n%b' "${1:-}" | config; }
    fresh
    rm -rf "$WWW" && mkdir -p "$WWW"
    release v1 1 null
    printf '%s  app.x86_64.flatpak\n%s  app.aarch64.flatpak\n' "$(sum v1)" "$(printf %064d 0)" > "$WWW/$d/v1/SHA256SUMS"
    release v1 1 null SHA256SUMS
    app
    ok "bundle: the latest release's, checked against SHA256SUMS & installed" "0 1 bundle v1" "$(run sync) $(did 'flatpak install --system --noninteractive --reinstall --bundle') $(cat "$tmp/root/installed")"
    ok "bundle: its release is kept" "org.example.App v1 app.x86_64.flatpak 1  bundle v1" "$(cat "$tmp/root/var/lib/stowah/flatpak/app")"
    ok "bundle: the download is cleaned up" "" "$(find "$tmp/root/var/lib/stowah" -name 'fetch.*')"
    : > "$LOG"
    ok "bundle: the same release again is not downloaded" "0 0 0" "$(run sync) $(did 'curl .*app.x86_64.flatpak') $(did 'flatpak install')"
    rm "$tmp/root/installed"
    ok "bundle: but is if the app is gone" "0 1" "$(run sync) $(did 'flatpak install .*--bundle')"
    echo "updated elsewhere" > "$tmp/root/installed"
    ok "bundle: or at another commit" "0 bundle v1" "$(run sync) $(cat "$tmp/root/installed")"
    : > "$LOG"
    release v2 2 "\"sha256:$(printf 'bundle v2\n' | sha256sum | cut -d' ' -f1)\""
    ok "bundle: a new release, checked against GitHub's digest" "0 1 bundle v2" "$(run sync) $(did 'flatpak install .*--bundle') $(cat "$tmp/root/installed")"
    release v3 3 "\"sha256:$(printf %064d 0)\""
    ok "bundle: a digest that does not match: fails, nothing installed" "1 bundle v2 1" "$(run sync) $(cat "$tmp/root/installed") $(grep -c 'does not match GitHub' "$tmp/out")"
    release v4 4 null app.x86_64.flatpak.sha256
    sum v4 > "$WWW/$d/v4/app.x86_64.flatpak.sha256"
    app "sha256 = \"$(sum v4)\"\n"
    ok "bundle: sha256 & ASSET.sha256 that match" "0 bundle v4" "$(run sync) $(cat "$tmp/root/installed")"
    release v5 5 null checksums.txt
    printf '%s *app.x86_64.flatpak\n' "$(sum v5)" > "$WWW/$d/v5/checksums.txt"
    ok "bundle: a sha256 pin that does not match: fails" "1 bundle v4" "$(run sync) $(cat "$tmp/root/installed")"
    app
    ok "bundle: checksums.txt" "0 bundle v5" "$(run sync) $(cat "$tmp/root/installed")"
    release v6 6 null
    ok "bundle: no checksum at all: fails" "1 bundle v5 1" "$(run sync) $(cat "$tmp/root/installed") $(grep -c 'set sha256' "$tmp/out")"
    app "tag = \"v2\"\n"
    ok "bundle: tag picks that release" "0 bundle v2" "$(run sync) $(cat "$tmp/root/installed")"
    : > "$LOG"
    fake flatpak 'case $1 in remotes) echo flathub ;; --default-arch) echo x86_64 ;; info) cat "$STOWAH_ROOT/installed" 2> /dev/null ;;
    install) [[ -z ${FLATPAK_RC:-} ]] || exit "$FLATPAK_RC"; env | grep -c GITHUB_TOKEN >> "$WWW/env"; [[ $* != *--bundle* ]] || cp "${@: -1}" "$STOWAH_ROOT/installed" ;; esac'
    ok "bundle: GITHUB_TOKEN goes on stdin, to the API alone" "0 0 Authorization: Bearer s3cret 0" "$(rm "$tmp/root/var/lib/stowah/flatpak/app" && GITHUB_TOKEN=s3cret run sync) $(grep -c s3cret "$LOG") $(cat "$WWW/header") $(cat "$WWW/env")"
    ok "bundle: status shows the release" "flatpak.app                      v2, bundle v2" "$(run status > /dev/null && head -1 "$tmp/out")"
    printf '[flatpak.app]\napp = "org.example.App"\ngithub = "o/r"\n' | config
    ok "bundle: an asset pattern matching two: fails" 1 "$(rm "$tmp/root/installed" && run sync)"
    app "tag = \"v9\"\n"
    ok "bundle: a release that is not there: fails" 1 "$(run sync)"
    app "tag = \"v5\"\n"
    rm -f "$tmp/root/var/lib/stowah/flatpak/app"
    ok "bundle: a failed install fails, & is tried again" "1 0 0 bundle v5" "$(FLATPAK_RC=1 run sync) $(find "$tmp/root/var/lib/stowah/flatpak" -type f | wc -l) $(run sync) $(cat "$tmp/root/installed")"
    for bad in 'github = "o"' 'github = "o/r"\nasset = "*.{a,b}.flatpak"' 'github = "o/r/x"' 'github = "o/r"\ntag = "../x"' 'github = "o/r"\nasset = "a/b"' 'github = "o/r"\nsha256 = "abc"' 'tag = "v1"' 'sha256 = "'"$(printf %064d 0)"'"'; do
        printf '[flatpak.x]\napp = "org.example.X"\n%b\n' "$bad" > "$tmp/c.toml"
        ok "bundle refused: $bad" 1 "$(run check -c "$tmp/c.toml")"
    done
    unset WWW

# Homebrew
[script]
brew:
    fake brew 'case $1 in bundle) exit "${BREW_RC:-0}" ;; esac'
    fresh
    echo 'brew "jq"' > "$tmp/Brewfile"
    printf '[brew.b]\nfile = "%s"\nuser = "%s"\n' "$tmp/Brewfile" "$ME" | config
    ok "brew bundle" "0 1 0" "$(run sync) $(did "brew bundle install --file=$tmp/Brewfile") $(did 'brew upgrade')"
    echo 'upgrade = true' >> "$tmp/root/etc/stowah/config.toml"
    run sync > /dev/null
    ok "brew upgrade" 1 "$(did 'brew upgrade')"
    ok "brew fails" 1 "$(BREW_RC=1 run sync)"
    fake brew '[[ $1 != bundle ]] || { sleep 5 & echo $! > "$STOWAH_ROOT/pid"; }'
    ok "what brew leaves running does not block the next run" "0 0" "$(run sync) $(run sync)"
    kill "$(< "$tmp/root/pid")"

# Extensions through systemd-sysupdate
[script]
sysupdate:
    fake sysupdate 'exit "${UP_RC:-0}"'
    fake systemd-sysext '[[ $1 != status ]] || echo "[{\"hierarchy\":\"/opt\",\"extensions\":\"none\"},{\"hierarchy\":\"/usr\",\"extensions\":[\"${MERGED:-t}\"]}]"; exit "${EXT_RC:-0}"'
    export STOWAH_SYSUPDATE="$tmp/bin/sysupdate"
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    ok "sysupdate" "0 1 1" "$(run sync) $(did 'sysupdate --component=t update') $(did 'systemd-sysext refresh')"
    : > "$LOG"
    ok "a failed update still merges what is there" "1 1" "$(UP_RC=1 run sync) $(did 'systemd-sysext refresh')"
    ok "left out of the merge fails" 1 "$(MERGED=other run sync)"
    echo 'check = "sleep 5 & echo $! > $STOWAH_ROOT/pid"' >> "$tmp/root/etc/stowah/config.toml"
    ok "what a check leaves running does not block the next run" "0 0" "$(run sync) $(run sync)"
    kill "$(< "$tmp/root/pid")"
    ok "a failed merge fails" 1 "$(EXT_RC=1 run sync)"

# What systemd-sysupdate installs is checked as the merge would, under the machine's image policy
[script]
policy:
    # list: the component's files are COMP (default t_) then VERSION.raw, in extensions or extensions.d
    fake sysupdate 'd=$STOWAH_ROOT/var/lib p=${COMP:-t_}
    if [[ " $* " == *" list "* || $* == *" list" ]]; then
        [[ -z ${LIST_RC:-} ]] || exit "$LIST_RC"
        [[ -z ${LIST_FAIL_AFTER:-} || ! -e $STOWAH_ROOT/updated ]] || exit 1
        v=${*: -1} files=()
        for f in "$d"/extensions/"$p"*.raw "$d"/extensions.d/"$p"*.raw "$d"/extensions/*.raw.v/"$p"*.raw; do [[ -f $f && ! -L $f ]] && files+=("$f"); done
        if [[ $v == list ]]; then
            printf "{\"all\":["; sep=; for f in "${files[@]}"; do x=${f##*/"$p"}; printf "%s\"%s\"" "$sep" "${x%.raw}"; sep=,; done; echo "]}"
        else
            for f in "${files[@]}"; do [[ ${f##*/} != "$p$v.raw" ]] || echo "{\"version\":\"$v\",\"installed\":true,\"contents\":[{\"path\":\"$f\"}]}"; done
        fi
        exit 0
    fi
    touch "$STOWAH_ROOT/updated"
    [[ -z ${VACUUM:-} ]] || rm -f "$STOWAH_ROOT/var/lib/extensions/$VACUUM" "$STOWAH_ROOT/var/lib/extensions.d/$VACUUM"
    [[ -z ${NEW:-} ]] || { mkdir -p "$STOWAH_ROOT/var/lib/extensions" && : > "$STOWAH_ROOT/var/lib/extensions/$NEW"; }
    [[ -z ${LINKV:-} ]] || { d=$STOWAH_ROOT/var/lib; mkdir -p "$d/extensions.d" "$d/extensions" && : > "$d/extensions.d/t_$LINKV.raw" && ln -sfn "../extensions.d/t_$LINKV.raw" "$d/extensions/t.raw"; }'
    fake systemd-analyze '[[ $1 == cat-config ]] || exit 0; if [[ -n ${CONF:-} ]]; then printf "%b" "$CONF"; elif [[ -n ${POLICY:-} ]]; then printf "[ConfExt]\nImagePolicy=no\n[SysExt]\nImagePolicy=%s\n" "$POLICY"; fi'
    # The release is named for the image's item (t, or for a download STATE/KIND/NAME/DIGEST/new, NAME), & says
    # SYSEXT_LEVEL=K for NAME-K, or else $LEVEL. REFUSE is a glob of images the policy refuses (with REFUSE_MSG,
    # REFUSE_RC, & HANG to take too long), REFUSE_POLICY one policy (for REFUSE_FOR); FLAKY refuses one mount.
    fake systemd-dissect 'm=${*: -1} raw=${*: -2:1} n=t; [[ $1 != --umount ]] || { rm -rf "${m:?}/usr" "$m/etc"; exit; }
    [[ $raw != */new ]] || n=$(basename "$(dirname "$(dirname "$raw")")")
    [[ " $* " != *" --mount "* ]] || for d in "$m/usr/lib" "$m/etc"; do mkdir -p "$d/extension-release.d" && printf "%s\n" "${LEVEL-SYSEXT_LEVEL=${n#*-}}" > "$d/extension-release.d/extension-release.$n"; done
    [[ -z ${REFUSE:-} || $raw != $REFUSE ]] || { [[ -z ${HANG:-} ]] || sleep 30; printf "%b\n" "${REFUSE_MSG-<27>$raw: Image does not match image policy.}" >&2; exit "${REFUSE_RC:-1}"; }
    [[ -z ${REFUSE_POLICY:-} || " $* " != *" --image-policy=$REFUSE_POLICY "* || $raw != ${REFUSE_FOR:-*} ]] || { echo "<27>$raw: Image does not match image policy." >&2; exit 1; }
    [[ -z ${FLAKY:-} || -e $FLAKY || " $* " != *" --mount "* ]] || { : > "$FLAKY"; echo "<27>$raw: Image does not match image policy." >&2; exit 1; }
    [[ ${DISSECT_RC:-0} == 0 ]] || printf "%b\n" "${DISSECT_ERR-<27>$raw: Image does not match image policy.}" >&2
    exit "${DISSECT_RC:-0}"'
    fake unshare '[[ -z ${UNSHARE_RC:-} ]] || exit "$UNSHARE_RC"; shift 3; exec "$@"'
    fake mount :
    fake mountpoint '[[ ${*: -1} == */mnt.* && -e ${*: -1}/usr ]]'
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    ok "a new image the policy takes merges" "0 1 1" "$(NEW=t_2.raw POLICY=root=signed+absent run sync) $(did 'systemd-dissect --image-policy=root=signed+absent --mount') $(did 'systemd-sysext refresh')"
    : > "$LOG"
    ok "one it refuses is removed, as an older one remains, & what was there merges" "1 no 1" "$(NEW=t_3.raw REFUSE='*t_3.raw' POLICY=root=signed+absent run sync) $([[ -e $tmp/root/var/lib/extensions/t_3.raw ]] && echo yes || echo no) $(did 'systemd-sysext refresh')"
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    ok "the only one is kept, & said loudly" "1 yes 1" "$(NEW=t_1.raw DISSECT_RC=1 POLICY=root=signed+absent run sync) $([[ -e $tmp/root/var/lib/extensions/t_1.raw ]] && echo yes) $(grep -c 'STAYS, as nothing older passes' "$tmp/out")"
    : > "$LOG"
    ok "with no policy set, nothing is checked, as before" "0 0" "$(NEW=t_4.raw run sync) $(did 'systemd-dissect.* --mount')"
    POLICY=root=signed+absent run sync > /dev/null
    ok "what the policy took is not checked again" "0 0" "$(
        : > "$LOG"
        POLICY=root=signed+absent run sync
    ) $(did 'systemd-dissect.* --mount')"
    # the policy as systemd reads it: spaces around =, an indented key, a header with spaces after it
    : > "$LOG"
    ok "ImagePolicy = with spaces" "0 1" "$(NEW=t_5.raw CONF='[SysExt]  \n   ImagePolicy = root=signed+absent  \n' run sync) $(did 'systemd-dissect --image-policy=root=signed+absent --mount')"
    : > "$LOG"
    ok "another section's is not taken" "0 0" "$(NEW=t_6.raw CONF='[ConfExt]\nImagePolicy=root=signed+absent\n[SysExt]\n' run sync) $(did 'systemd-dissect.* --mount')"
    mkdir -p "$tmp/root/etc/systemd/sysext.conf.d" && printf '# ImagePolicy=root=signed\n' > "$tmp/root/etc/systemd/sysext.conf.d/x.conf"
    ok "with no systemd-analyze, a commented-out policy does not stop it" 0 "$(STOWAH_ANALYZE=/nonexistent run sync)"
    printf '[SysExt]\n  ImagePolicy = root=signed+absent\n' > "$tmp/root/etc/systemd/sysext.conf.d/x.conf"
    ok "with no systemd-analyze & a policy file, it stops" "1 1" "$(STOWAH_ANALYZE=/nonexistent run sync) $(grep -c 'systemd-analyze is missing' "$tmp/out")"
    rm -r "$tmp/root/etc/systemd"
    ok "with neither, it goes on" 0 "$(STOWAH_ANALYZE=/nonexistent run sync)"

# The same where the images are in extensions.d & extensions has a link, systemd-sysupdate's CurrentSymlink
[script]
links:
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    ln=$tmp/root/var/lib/extensions/t.raw
    ok "a linked image the policy takes merges" "0 t_1.raw 1" "$(LINKV=1 POLICY=root=signed+absent run sync) $(basename "$(readlink "$ln")") $(did "systemd-dissect --image-policy=root=signed+absent --mount --read-only $tmp/root/var/lib/extensions.d/t_1.raw")"
    ok "one it refuses: the link goes back & the new image goes" "1 t_1.raw no" "$(LINKV=2 REFUSE='*t_2.raw' POLICY=root=signed+absent run sync) $(basename "$(readlink "$ln")") $([[ -e $tmp/root/var/lib/extensions.d/t_2.raw ]] && echo yes || echo no)"
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    ok "with nothing before: the link goes, the image stays" "1 no yes" "$(LINKV=1 DISSECT_RC=1 POLICY=root=signed+absent run sync) $([[ -L $ln ]] && echo yes || echo no) $([[ -e $tmp/root/var/lib/extensions.d/t_1.raw ]] && echo yes)"
    ext=$tmp/root/var/lib/extensions
    # a link goes back as it was written, relative
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    LINKV=1 POLICY=root=signed+absent run sync > /dev/null
    ok "a refused link goes back as it was written" "1 ../extensions.d/t_1.raw" "$(LINKV=2 REFUSE='*t_2.raw' POLICY=root=signed+absent run sync) $(readlink "$ext/t.raw")"
    # what the link pointed at was vacuumed during the update: no link to nothing
    ok "with the old image vacuumed, the link goes rather than dangle" "1 no" "$(VACUUM=t_1.raw LINKV=3 DISSECT_RC=1 POLICY=root=signed+absent run sync) $([[ -L $ext/t.raw ]] && echo yes || echo no)"

# Which images are older ones of the same component, to go back to
[script]
older:
    # a file: the old instance vacuumed during the update leaves nothing older
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" && : > "$ext/t_1.raw"
    ok "the old file vacuumed: the new one stays, said loudly" "1 t_2.raw 1" "$(VACUUM=t_1.raw NEW=t_2.raw DISSECT_RC=1 POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ") $(grep -c STAYS "$tmp/out")"
    # another extension whose name starts the same is not an older one, & is not looked at
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" && : > "$ext/tailscale.raw"
    ok "tailscale.raw is not an older t: t_1.raw stays" "1 t_1.raw tailscale.raw" "$(NEW=t_1.raw DISSECT_RC=1 POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    ok "another extension's new image is checked too, & left alone if refused" "1 yes 1" "$(NEW=tailscale_2.raw REFUSE='*tailscale_2.raw' POLICY=root=signed+absent run sync) $([[ -e $ext/tailscale_2.raw ]] && echo yes) $(grep -c 'does not list it as component t' "$tmp/out")"
    # what is the component's comes from systemd-sysupdate, not from the item's name
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" && : > "$ext/devtools_1.raw"
    ok "a component whose images are named otherwise: the refused one is checked & removed" "1 devtools_1.raw" "$(COMP=devtools_ NEW=devtools_2.raw REFUSE='*devtools_2.raw' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" && : > "$ext/t-extra.raw"
    ok "t-extra.raw is not an older t: t_1.raw stays" "1 t-extra.raw t_1.raw 1" "$(NEW=t_1.raw REFUSE='*t_1.raw' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ") $(grep -c STAYS "$tmp/out")"
    ok "an older image the policy refuses too is not one to go back to, & is said again" "1 t-extra.raw t_1.raw t_2.raw 2" "$(NEW=t_2.raw REFUSE='*t_[12].raw' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ") $(grep -c STAYS "$tmp/out")"
    : > "$LOG"
    ok "systemd-sysupdate cannot list the component: nothing is updated" "1 0 1" "$(LIST_RC=1 POLICY=root=signed+absent run sync) $(did 'sysupdate --component=t update') $(grep -c 'cannot tell from systemd-sysupdate' "$tmp/out")"
    ok "with no policy, it is not asked, as before" 0 "$(LIST_RC=1 run sync)"
    # list fails after the update: checked all the same, nothing deleted, & checked again by the next run
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" && : > "$ext/t_1.raw"
    ok "list fails after the update: the refused image is left, said, & the run fails" "1 t_1.raw t_2.raw 1" "$(LIST_FAIL_AFTER=1 NEW=t_2.raw REFUSE='*t_2.raw' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ") $(grep -c 'does not list it as component t' "$tmp/out")"
    rm -f "$tmp/root/updated"
    ok "the next run checks it again & removes it" "1 t_1.raw" "$(REFUSE='*t_2.raw' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    ok "& then all is well" 0 "$(POLICY=root=signed+absent run sync)"
    # list fails after the update: another item's refused link is not this one's to touch
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" "$tmp/root/srv" && : > "$tmp/root/srv/o_1.raw" && : > "$tmp/root/srv/o_2.raw" && ln -s ../../../srv/o_2.raw "$ext/o.raw"
    ok "list fails after the update: another item's refused link stays as it is" "1 ../../../srv/o_2.raw 1" "$(LIST_FAIL_AFTER=1 REFUSE='*o_2.raw' POLICY=root=signed+absent run sync) $(readlink "$ext/o.raw") $(grep -c 'o.raw is refused, .*(it could not tell)' "$tmp/out")"

# What the policy took is checked again if the image or the systemd that reads it changes
[script]
again:
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" && : > "$ext/t_1.raw"
    POLICY=root=signed+absent run sync > /dev/null
    : > "$LOG"
    touch -d '-1 day' "$ext/t_1.raw"
    ok "a changed image is checked again" 1 "$(
        POLICY=root=signed+absent run sync > /dev/null
        did 'systemd-dissect.* --mount --read-only .*t_1.raw'
    )"
    : > "$LOG"
    ok "another OS release checks again" 1 "$(
        mkdir -p "$tmp/root/usr/lib" && echo VERSION_ID=99 > "$tmp/root/usr/lib/os-release"
        POLICY=root=signed+absent run sync > /dev/null
        did 'systemd-dissect.* --mount --read-only .*t_1.raw'
    )"

# A check that could not run changes nothing, & a refusal is believed only when it comes twice
[script]
refusals:
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" && : > "$ext/t_1.raw"
    POLICY=root=signed+absent run sync > /dev/null
    ok "the check cannot run: the new image is left, said, & the run fails" "1 t_1.raw t_2.raw 2" "$(UNSHARE_RC=1 NEW=t_2.raw REFUSE='*t_2.raw' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ") $(grep -c 'could not be checked under' "$tmp/out")"
    # what systemd says is a refusal is one; any other failure is not the image's doing
    for err in '<27>Failed to set up loopback device for x: No such device or address' \
        '<31>Validation of dm-verity signature failed via the kernel, trying userspace validation instead: Key was rejected by service\n<27>Failed to mount: No space left on device' \
        "<31>Partition root discovered with policy 'unprotected' but 'signed+absent' was required, refusing.\n<27>Failed to allocate memory" \
        '<31>x: Image does not match image policy.' '<6>Image lacks recognized signature.'; do
        ok "not a refusal ($err): kept" "1 t_1.raw t_2.raw" "$(REFUSE='*t_2.raw' REFUSE_MSG=$err NEW=t_2.raw POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    done
    ok "a check that hangs is stopped: kept" "1 t_1.raw t_2.raw" "$(HANG=1 STOWAH_DISSECT_TIMEOUT=1 REFUSE='*t_2.raw' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    ok "a check that hangs says it timed out" "1" "$(grep -c 'systemd-dissect timed out after 1s (it may be waiting for a passphrase' "$tmp/out")"
    ok "a refusal's words with another exit code: kept" "1 t_1.raw t_2.raw" "$(REFUSE='*t_2.raw' REFUSE_RC=2 POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    rm -f "$tmp/flake"
    ok "a refusal that does not come again: kept" "0 t_1.raw t_2.raw" "$(FLAKY=$tmp/flake POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    ok "a refusal twice: removed" "1 t_1.raw t_2.raw" "$(NEW=t_3.raw REFUSE='*t_3.raw' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    ok "an unrecognised signature, twice: removed" "1 t_1.raw t_2.raw" "$(NEW=t_4.raw REFUSE='*t_4.raw' REFUSE_MSG='<27>Image lacks recognized signature.' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"
    ok "unlocking not permitted, twice: removed" "1 t_1.raw t_2.raw" "$(NEW=t_5.raw REFUSE='*t_5.raw' REFUSE_MSG='<27>Unlocking of Verity/LUKS volumes not permitted by policy.' POLICY=root=signed+absent run sync) $(find "$ext" -mindepth 1 -printf "%f\n" | LC_ALL=C sort | paste -sd " ")"

# If no certificate fits, it is said, with what to do
[script]
no-certificate:
    # A kernel built without the check of signatures makes systemd say "busy": told from a busy device by what else it says,
    # as seen on both kernels, & by the kernel's parameters. VERITY is those, FS what /etc is on
    fake stat '[[ $1 == -f ]] && echo "${FS:-ext2/ext3}" || exec /usr/bin/stat "$@"'
    try="<31>Validation of dm-verity signature failed via the kernel, trying userspace validation instead: Device or resource busy"
    unknown="<31>Userspace PKCS#7 validation failed: error:10800080:PKCS7 routines::signer certificate not found"
    neither="<31>Activation of signed Verity volume worked neither via the kernel nor in userspace, can't activate."
    nofit="$try\n$unknown\n$neither"
    fits="$try\n<31>Userspace PKCS#7 validation succeeded.\n<31>Verity activation via userspace signature logic worked, activating by root hash.\n<31>Activation of Verity via root hash failed: Device or resource busy"
    busy='<27>Failed to decrypt/set up image: Device or resource busy'
    said() { # said REFUSE_MSG: the exit code, is the image kept, & how many lines say: no certificate fits, what to add, whose rights are wrong, the check failed
        fresh
        printf '[sysext.t]\nsysupdate = "t"\n' | config
        mkdir -p "$ext" "$tmp/root/etc/verity.d" "$tmp/root/sys/module/dm_verity/parameters" && : > "$ext/t_1.raw"
        : > "$tmp/root/etc/verity.d/fine.crt"
        for p in ${VERITY-prefetch_cluster}; do : > "$tmp/root/sys/module/dm_verity/parameters/$p"; done
        [[ -z ${LOOSE:-} ]] || (cd "$tmp/root" && : >> etc/verity.d/mine.crt && chmod g+w "$LOOSE")
        echo "$(STOWAH_TRUST_OWNER=$(id -u) NEW=t_2.raw REFUSE='*t_2.raw' REFUSE_MSG=$1 POLICY=root=signed+absent run sync)" \
            "$([[ -e $ext/t_2.raw ]] && echo kept || echo removed)" \
            "$(grep -c 'under the image policy of this machine.*(no certificate that counts there fits its signature)' "$tmp/out")" \
            "$(grep -c "if you trust who signed it, add that certificate to the disk's /etc/verity.d; see" "$tmp/out")" \
            "$(grep -c "so it does not count: $tmp/root/${LOOSE:-.*}\. If" "$tmp/out")" \
            "$(grep -c 'the check itself failed' "$tmp/out")"
    }
    ok "no certificate fits: said, refused twice" "1 removed 2 2 0 0" "$(said '<27>Image lacks recognized signature.')"
    ok "& the one others can write is named" "1 removed 2 2 2 0" "$(LOOSE=etc/verity.d/mine.crt said '<27>Image lacks recognized signature.')"
    ok "or the folder they can" "1 removed 2 2 2 0" "$(LOOSE=etc/verity.d said '<27>Image lacks recognized signature.')"
    ok "on a kernel without the check of signatures: the same" "1 removed 2 2 0 0" "$(said "$nofit\n$busy")"
    ok "& with no certificate at all" "1 removed 2 2 0 0" "$(said "$try\n<31>No userspace dm-verity certificates found.\n$neither\n$busy")"
    ok "& the one others can write is named there too" "1 removed 2 2 2 0" "$(LOOSE=etc/verity.d/mine.crt said "$nofit\n$busy")"
    # not certain: said, but kept
    ok "a kernel with that check, which may know the certificate: kept" "1 kept 1 1 0 0" "$(VERITY="prefetch_cluster require_signatures" said "$nofit\n$busy")"
    ok "dm-verity not loaded, so nothing known of the kernel: kept" "1 kept 1 1 0 0" "$(VERITY="" said "$nofit\n$busy")"
    ok "systemd told not to look at the certificates: kept" "1 kept 1 1 0 0" \
        "$(said "$try\n<31>Userspace dm-verity signature authentication disabled via \$SYSTEMD_ALLOW_USERSPACE_VERITY environment variable.\n$neither\n$busy")"
    ok "a certificate that could not be read: kept" "1 kept 1 1 0 0" "$(said "<31>Failed to open '/usr/lib/verity.d/a.crt', ignoring: Cannot allocate memory\n$nofit\n$busy")"
    ok "nor on a kernel with that check" "1 kept 1 1 0 0" "$(said "<31>Failed to open '/usr/lib/verity.d/a.crt', ignoring: Cannot allocate memory\n<27>Image lacks recognized signature.")"
    ok "one that fits in another try: kept" "1 kept 1 1 0 0" "$(said "$nofit\n$fits\n$busy")"
    for no in "$nofit\n$busy" '<27>Image lacks recognized signature.'; do # the second as a kernel with that check has it
        ok "a certificate left out only as /etc may not last: kept" "1 kept 1 1 0 0" "$(FS=overlayfs said "$no")"
        ok "& why is said" 1 "$(grep -c 'the certificates in /etc/verity.d were left out' "$tmp/out")"
    done
    ok "a busy device & a certificate that fits: the check failed" "1 kept 0 0 0 1" "$(said "$fits\n$busy")"
    ok "busy for another reason: the check failed" "1 kept 0 0 0 1" "$(LOOSE=etc/verity.d/mine.crt said "$busy")"
    ok "busy under a policy that takes it unsigned, too: the check failed" "1 kept 0 0 0 1" \
        "$(said "$nofit\n<31>Activation of signed Verity volume without validating signature is permitted by policy. Continuing.\n$busy")"
    ok "no signature at all: a certificate would not help" "1 removed 0 0 0 0" "$(LOOSE=etc/verity.d/mine.crt said '<27>x: Image does not match image policy.')"
    rm "$tmp/bin/stat"

# Images & certificates in other places: a .raw.v directory, links that lead elsewhere, a certificate that goes
[script]
elsewhere:
    # a versioned directory, NAME.raw.v
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext/t.raw.v" && : > "$ext/t.raw.v/t_1.raw"
    ok "in a .raw.v directory: the refused one is removed, the older one stays" "1 t_1.raw" "$(NEW=t.raw.v/t_2.raw REFUSE='*t_2.raw' POLICY=root=signed+absent run sync) $(find "$ext/t.raw.v" -mindepth 1 -printf "%f\n" | paste -sd " ")"
    # a refused link to an image that is not the component's is left, & said
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" "$tmp/root/srv" && : > "$tmp/root/srv/x.raw" && ln -s ../../../srv/x.raw "$ext/x.raw"
    ok "a refused link to what is not the component's is left" "1 yes yes 1" "$(REFUSE='*x.raw' POLICY=root=signed+absent run sync) $([[ -L $ext/x.raw ]] && echo yes) $([[ -e $tmp/root/srv/x.raw ]] && echo yes) $(grep -c 'does not list .*x.raw as component t' "$tmp/out")"
    # a verity.d that is a link elsewhere is hidden too; one that is /usr/lib/verity.d is not
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$tmp/root/usr/lib/verity.d" "$tmp/root/srv/certs" "$tmp/root/run"
    ln -s ../srv/certs "$tmp/root/etc/verity.d"
    ln -s ../usr/lib/verity.d "$tmp/root/run/verity.d"
    ok "the certificates that count are put over /usr/lib/verity.d, a linked /etc/verity.d is hidden, a /run/verity.d that is /usr/lib/verity.d is not" "0 1 1 0" "$(NEW=t_1.raw POLICY=root=signed+absent run sync) $(did "mount --bind -o ro .*/certs $tmp/root/usr/lib/verity.d") $(did "mount -t tmpfs -o ro,mode=0755 none $tmp/root/etc/verity.d") $(did "mount -t tmpfs -o ro,mode=0755 none $tmp/root/run/verity.d")"
    # what the policy took is checked again when a certificate goes
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    mkdir -p "$ext" "$tmp/root/usr/lib/verity.d" && : > "$ext/t_1.raw" && echo A > "$tmp/root/usr/lib/verity.d/a.crt"
    POLICY=root=signed+absent run sync > /dev/null
    ok "another certificate checks again" "0 1" "$(
        : > "$LOG"
        POLICY=root=signed+absent run sync > /dev/null
        did 'systemd-dissect.* --mount'
    ) $(
        rm "$tmp/root/usr/lib/verity.d/a.crt"
        POLICY=root=signed+absent run sync > /dev/null
        did 'systemd-dissect.* --mount'
    )"

# Which certificates the next start trusts: NAME=TEXT of each, NAME= for one that only hides its namesake
[script]
certificates:
    # /etc is on ETCFS. Given awk, a confext is merged on it, & umount shows the disk's: DISK in its place.
    fake stat '[[ $1 == -f ]] && echo "${ETCFS-ext2/ext3}" || exec /usr/bin/stat "$@"'
    fake umount 'rm -rf "$2" && mv "$DISK" "$2"'
    trusts() { # trusts KIND [TRUST]
        rm -rf "$tmp/work" && mkdir "$tmp/work"
        (
            # shellcheck source=/dev/null
            . "$stowah"
            next_certs "$tmp/root" "$1" "${2:-}" "$(id -u)" "$tmp/work" || echo failed
            cd "$tmp/work/certs" && for f in *; do printf '%s=%s ' "$f" "$(< "$f")"; done
        ) 2>&1 | sed 's/ $//'
    }
    certs() { # certs DIR NAME=TEXT...
        local c d=$1
        mkdir -p "$d"
        for c in "${@:2}"; do echo "${c#*=}" > "$d/${c%%=*}"; done
    }
    etc=$tmp/root/etc/verity.d usr=$tmp/root/usr/lib/verity.d DISK=$tmp/disk
    export DISK
    fresh
    ok "no certificate anywhere" "|" "$(trusts confext)|$(trusts sysext)"
    certs "$usr" a.crt=A
    certs "$etc" b.crt=B b.key=K
    certs "$tmp/root/run/verity.d" r.crt=R
    ok "the image's & the disk's, not /run's, nor a key beside it" "a.crt=A b.crt=B|a.crt=A b.crt=B" "$(trusts confext)|$(trusts sysext)"
    for fs in overlayfs tmpfs ""; do
        ok "an /etc on '$fs', which may not last: not its" "a.crt=A|a.crt=A b.crt=" "$(ETCFS=$fs trusts confext)|$(ETCFS=$fs trusts sysext)"
    done
    mkdir -p "$tmp/root/var/lib/confexts" && : > "$tmp/root/var/lib/confexts/x.raw"
    ok "a confext waits to be merged: a sysext cannot count on /etc" "a.crt=A b.crt=B|a.crt=A b.crt=" "$(trusts confext)|$(trusts sysext)"
    fresh
    certs "$usr" a.crt=A same.crt=S
    certs "$etc" a.crt=X w.crt=W
    ln -s /etc/hostname "$etc/l.crt" && ln -s ../../usr/lib/verity.d/same.crt "$etc/same.crt" && ln -s /dev/null "$etc/n.crt" && mkdir "$etc/d.crt"
    chmod g+w "$etc/w.crt"
    ok "/etc's comes before the image's of its name; a link, a folder or one others can write does not count" "a.crt=X d.crt= l.crt= n.crt= same.crt=S w.crt=" "$(trusts confext)"
    ln "$etc/a.crt" "$etc/hard link.crt"
    ok "a hard link is the same file, & a name may hold spaces" "a.crt=X d.crt= hard link.crt=X l.crt= n.crt= same.crt=S w.crt=" "$(trusts confext)"
    rm "$etc/hard link.crt"
    chmod o+w "$etc"
    ok "nor does any in a folder others can write" "a.crt= d.crt= l.crt= n.crt= same.crt=S w.crt=" "$(trusts confext)"
    fresh
    certs "$etc" b.crt=B
    mv "$etc" "$tmp/root/etc/elsewhere" && ln -s elsewhere "$etc"
    ok "nor one in a folder that is a link" "b.crt=" "$(trusts confext)"
    rm "$etc" && mv "$tmp/root/etc/elsewhere" "$etc"
    ok "another user's does not count" "b.crt=" "$(
        id() { echo 54321; }
        trusts confext
    )"
    # one that cannot be read is not known, rather than not trusted, as what is not trusted is removed
    fresh
    certs "$usr" a.crt=A
    certs "$etc" b.crt=B
    ln -s nothing "$usr/gone.crt"
    ok "a link to nothing is no certificate" "a.crt=A b.crt=B" "$(trusts confext)"
    chmod 000 "$usr/a.crt"
    ok "one of the image's that cannot be read: fails" 1 "$(trusts confext | grep -c '^failed')"
    chmod 644 "$usr/a.crt" && chmod 000 "$etc/b.crt"
    ok "nor one of /etc's" 1 "$(trusts confext | grep -c '^failed')"
    # a merged confext: the disk's /etc is under it
    fake awk '[[ $* == */proc/self/mountinfo ]] || exec /usr/bin/awk "$@"'
    merged() { # merged NAME=TEXT... -- NAME=TEXT...: the disk's, then the merged /etc's
        fresh
        rm -rf "$DISK"
        certs "$usr" a.crt=A
        mkdir -p "$DISK"
        while [[ $1 != -- ]]; do certs "$DISK/verity.d" "$1" && shift; done
        shift
        mkdir -p "$tmp/root/etc"
        [[ $# == 0 ]] || certs "$etc" "$@"
    }
    both() { # the confexts' & the sysexts', from the same start
        local c
        merged "$@" && c=$(trusts confext) && merged "$@" && echo "$c|$(trusts sysext)"
    }
    ok "merged: one on the disk counts" "a.crt=A b.crt=B|a.crt=A b.crt=B" "$(both b.crt=B -- b.crt=B)"
    ok "one only in the writable layer or the confext does not" "a.crt=A|a.crt=A b.crt=" "$(both -- b.crt=B)"
    ok "one the confext replaces: not for a sysext" "a.crt=A b.crt=B|a.crt=A b.crt=" "$(both b.crt=B -- b.crt=C)"
    ok "one the writable layer removed: not for a sysext" "a.crt=A b.crt=B|a.crt=A" "$(both b.crt=B --)"
    ok "the confext hides the image's: not for a sysext" "a.crt=A|a.crt=" "$(both -- a.crt=X)"
    merged b.crt=B -- b.crt=B
    rm -r "$DISK"
    ok "the confext cannot be taken off: fails" 1 "$(trusts confext 2>&1 | grep -c '^failed')"
    rm "$tmp/bin/awk" "$tmp/bin/stat" "$tmp/bin/umount"
    # of another root, its own alone
    fresh
    certs "$usr" a.crt=A
    certs "$etc" b.crt=B
    rm -rf "$tmp/os"
    certs "$tmp/os/usr/lib/verity.d" c.crt=C
    certs "$tmp/os/etc/verity.d" d.crt=D
    ok "with --trust-root, that OS's own in /usr & /etc" "c.crt=C d.crt=D" "$(trusts sysext "$tmp/os")"

# A policy that cannot be read stops it, rather than reading as no policy
[script]
unreadable:
    fresh
    printf '[sysext.t]\nsysupdate = "t"\n' | config
    install -D -m 0000 /dev/null "$tmp/root/etc/systemd/sysext.conf.d/x.conf"
    if [[ -r $tmp/root/etc/systemd/sysext.conf.d/x.conf ]]; then
        ok "skipped as root: an unreadable policy file" 1 1
    else
        ok "an unreadable policy file stops it" "1 1" "$(run sync) $(grep -c 'cannot read /etc/systemd/sysext.conf.d/x.conf' "$tmp/out")"
        ok "& without systemd-analyze" "1 1" "$(STOWAH_ANALYZE=/nonexistent run sync) $(grep -c 'cannot read /etc/systemd/sysext.conf.d/x.conf' "$tmp/out")"
    fi
    # the fetch path fails closed too, with no systemd-analyze to read the policy
    fake skopeo 'if [[ $1 == inspect ]]; then echo manifest; exit; fi
    for a; do [[ $a != dir:* ]] || { d=${a#dir:}; mkdir -p "$d" && echo "{\"layers\":[{\"digest\":\"sha256:ab\"}]}" > "$d/manifest.json" && : > "$d/ab"; }; done'
    fresh
    : > "$tmp/k.pub"
    printf '[sysext.f]\nimage = "ghcr.io/a/f:1"\nkey = "%s"\n' "$tmp/k.pub" | config
    mkdir -p "$tmp/root/etc/systemd/sysext.conf.d" && printf '[SysExt]\nImagePolicy=root=signed+absent\n' > "$tmp/root/etc/systemd/sysext.conf.d/x.conf"
    ok "fetched, with no systemd-analyze & a policy: refused, never mounted without it" "1 0 1" "$(STOWAH_ANALYZE=/nonexistent run sync) $(did 'systemd-dissect.* --mount') $(grep -c 'systemd-analyze is missing' "$tmp/out")"

# `stowah rollback` puts back the previous version, but not one signed with a key that is no longer the item's
[script]
rollback:
    fake skopeo 'if [[ $1 == inspect ]]; then echo "${NEW:-}"; exit; fi
    for a; do [[ $a != dir:* ]] || { d=${a#dir:}; mkdir -p "$d" && echo "{\"layers\":[{\"digest\":\"sha256:ab\"}]}" > "$d/manifest.json" && echo image > "$d/ab"; }; done'
    fresh
    echo old > "$tmp/k.pub"
    printf '[sysext.f]\nimage = "ghcr.io/a/f:1"\nkey = "%s"\n' "$tmp/k.pub" | config
    live() { basename "$(dirname "$(readlink "$ext/f.raw")")"; }
    export MERGED=f
    NEW=one run sync > /dev/null
    one=$(live)
    NEW=two run sync > /dev/null
    two=$(live)
    ok "two versions" yes "$([[ -n $one && $one != "$two" ]] && echo yes)"
    echo new > "$tmp/k.pub"
    ok "the previous version has another key: it is not put back, & the live one is not held back" "1 $two 1 no" \
        "$(run rollback sysext.f) $(live) $(grep -c 'the previous version was signed with another key' "$tmp/out") $([[ -e $tmp/root/var/lib/stowah/sysext/f/rejected ]] && echo yes || echo no)"
    echo old > "$tmp/k.pub"
    state=$tmp/root/var/lib/stowah/sysext/f
    mv "$state/$one/key" "$tmp/key"
    ok "without its key file: said as that" "1 $two 1" "$(run rollback sysext.f) $(live) $(grep -c 'has no key file' "$tmp/out")"
    mv "$tmp/key" "$state/$one/key"
    ok "a rollback that fails holds nothing back" "1 $two no" "$(EXT_RC=1 run rollback sysext.f) $(live) $([[ -s $state/rejected ]] && echo yes || echo no)"
    ok "with its key it is" "0 $one" "$(run rollback sysext.f) $(live)"
    ok "& status names the one held back" 1 "$(run status > /dev/null && grep -c "^sysext.f  *${one:0:12}, HOLDS BACK ${two:0:12}$" "$tmp/out")"
    NEW=three run sync > /dev/null
    ok "until a newer one is in place" "0" "$(run status > /dev/null && grep -c 'HOLDS BACK' "$tmp/out")"
    : > "$(readlink "$ext/f.raw")"
    ok "an empty version is replaced: the one before it stays the one to go back to" "0 0 $one" "$(NEW=four run sync) $(run rollback sysext.f) $(live)"
    unset MERGED
    : > "$tmp/k.pub"

# What is installed is checked again at each sync: if the next start would refuse it, it stays, but that is said & the run fails
[script]
installed:
    fake systemd-confext '[[ $1 != status ]] || echo "[{\"hierarchy\":\"/etc\",\"extensions\":[\"${MERGED_C-c}\"]}]"'
    fake skopeo 'if [[ $1 == inspect ]]; then [[ -z ${DOWN:-} ]] || exit 1; echo "${*: -1} $([[ $* != *"${ITEM:-/f:}"* ]] || echo "${NEW:-}")"; exit; fi
    for a; do [[ $a != dir:* ]] || { d=${a#dir:}; mkdir -p "$d" && echo "{\"layers\":[{\"digest\":\"sha256:ab\"}]}" > "$d/manifest.json" && echo image > "$d/ab"; }; done'
    fresh
    for i in sysext.f sysext.g confext.c; do printf '[%s]\nimage = "ghcr.io/a/%s:1"\nkey = "%s"\n' "$i" "${i#*.}" "$tmp/k.pub"; done | config
    export MERGED='f","g'
    said() { grep -c "$1" "$tmp/out"; }
    status() { # status PATTERN: how many lines of it say so
        run status > /dev/null
        said "$1"
    }
    live() { readlink "$tmp/root/var/lib/${2:-extensions}/$1.raw" | sed 's|.*/\([0-9a-f]*\)/[^/]*$|\1|'; }
    ok "three installed" 0 "$(run sync)"
    first=$(live f) c=$(live c confexts)
    : > "$LOG"
    ok "each is mounted once a run to check it again" "0 3 3" "$(run sync) $(said ': up to date') $(did 'systemd-dissect.* --mount')"
    : > "$LOG"
    ok "one the next start would refuse: it stays, nothing is merged, said, never up to date, the run fails" "1 $first 0 1 0" \
        "$(REFUSE='*/f.raw' run sync sysext.f) $(live f) $(did 'systemd-sysext refresh') $(said 'sysext.f: THE NEXT START WOULD REFUSE') $(said 'up to date')"
    ok "& status says so, of that one" "1 1" "$(status '^sysext.f .*THE NEXT START WOULD REFUSE IT') $(status 'WOULD REFUSE')"
    : > "$LOG"
    ok "not merged either: not merged for it" "1 0" "$(MERGED=g REFUSE='*/f.raw' run sync sysext.f) $(did 'systemd-sysext refresh')"
    ok "a confext too: it stays" "1 $c 1" "$(REFUSE='*/c.raw' run sync confext.c) $(live c confexts) $(said 'confext.c: THE NEXT START WOULD REFUSE')"
    ok "the other items are done: another sysext gets its new version" "1 1 1" "$(ITEM=/g: NEW=2 REFUSE='*/f.raw' run sync) $(said 'sysext.g: now') $(said 'confext.c: up to date')"
    ok "the registry cannot be reached: said all the same" "1 1" "$(DOWN=1 REFUSE='*/f.raw' run sync sysext.f) $(said 'THE NEXT START WOULD REFUSE')"
    ok "a refusal that does not come again is none" "0 1" "$(rm -f "$tmp/flake" && FLAKY=$tmp/flake run sync sysext.f) $(said 'up to date')"
    ok "trusted again: status is as before" 0 "$(status 'sysext.*WOULD REFUSE')"
    ok "it cannot be checked: it stays, said, the run fails" "1 $first 1 0" \
        "$(UNSHARE_RC=1 run sync sysext.f) $(live f) $(said 'the version installed could not be checked') $(said 'up to date\|WOULD REFUSE')"
    : > "$LOG"
    ok "& is merged if it was not, as before" "1 1" "$(MERGED=g UNSHARE_RC=1 run sync sysext.f) $(did 'systemd-sysext refresh')"
    REFUSE='*/f.raw' run sync sysext.f > /dev/null
    ok "a newer version that passes solves it" "0 1 yes" "$(NEW=2 REFUSE='*/f.raw' run sync sysext.f) $(said 'sysext.f: now') $([[ $(live f) != "$first" ]] && echo yes)"
    ok "& status no longer says it" 0 "$(status 'sysext.*WOULD REFUSE')"
    echo 'check = "false"' > "$tmp/check" && sed -i "/a\/f:1/r $tmp/check" "$tmp/root/etc/stowah/config.toml"
    NEW=3 run sync sysext.f > /dev/null
    ok "the newest is held back & what is installed would be refused: fails" "1 1 1" "$(NEW=3 REFUSE='*/f.raw' run sync) $(said 'sysext.f: holding back') $(said 'sysext.f: the next start would refuse the version installed')"
    unset MERGED

# After a version that failed its check, the settings of the one in place are loaded again, by a later run if need be
[script]
reload:
    # /etc & what is merged follow the links. The check loads what is in /etc: a bad version, & then fails; others only while nothing is down
    fake systemd-confext 'cd "$STOWAH_ROOT"; l=run/confexts/c.raw; [[ -L $l ]] || l=var/lib/confexts/c.raw
    if [[ $1 == refresh ]]; then rm -f unmerged; cat "$l" > files 2> /dev/null || echo host > files; exit; fi
    [[ -L $l && ! -e unmerged ]] && n=c || n=none
    echo "[{\"hierarchy\":\"/etc\",\"extensions\":[\"$n\"]}]"'
    fake skopeo 'if [[ $1 == inspect ]]; then echo "$NEW"; exit; fi
    for a; do [[ $a != dir:* ]] || { d=${a#dir:}; mkdir -p "$d" && echo "{\"layers\":[{\"digest\":\"sha256:ab\"}]}" > "$d/manifest.json" && echo "$NEW" > "$d/ab"; }; done'
    fresh
    printf '[confext.c]\nimage = "ghcr.io/a/c:1"\nkey = "%s"\ncheck = "cd $STOWAH_ROOT; if grep bad files; then cp files loaded; false; else test ! -e down && cp files loaded; fi"\n' "$tmp/k.pub" | config
    now() { (cd "$tmp/root" && echo "$(< files) $(< loaded)"); }
    ok "the first one fails its check: the host's own settings are loaded again" "1 host host" "$(NEW=bad1 run sync) $(now)"
    ok "the next one passes" "0 A A" "$(NEW=A run sync) $(now)"
    touch "$tmp/root/down"
    ok "one fails, & loading the old settings too" "1 A bad2" "$(NEW=bad2 run sync) $(now)"
    ok "the next run fails, as they are still not loaded" "1 A bad2" "$(NEW=bad2 run sync) $(now)"
    rm "$tmp/root/down"
    ok "& loads them once it can" "0 A A" "$(NEW=bad2 run sync) $(now)"
    echo other > "$tmp/root/loaded"
    ok "after which the check is not run again" "0 A other" "$(NEW=bad2 run sync) $(now)"
    touch "$tmp/root/unmerged"
    ok "one held back, & the old one not merged: merged again" "0 no" "$(NEW=bad2 run sync) $([[ -e $tmp/root/unmerged ]] && echo yes || echo no)"
    touch "$tmp/root/down"
    NEW=bad3 run sync > /dev/null
    rm "$tmp/root/down"
    ok "loaded too if the registry has the old one again" "0 A A" "$(NEW=A run sync) $(now)"
    touch "$tmp/root/down"
    NEW=bad4 run sync > /dev/null
    sed -i "/^check/d" "$tmp/root/etc/stowah/config.toml" && NEW=A run sync > /dev/null
    : > "$LOG"
    ok "nothing waits for a check that the config no longer has" "0 0" "$(NEW=A run sync) $(grep -c "systemd-confext refresh" "$LOG")"

# Kernel-bound sysexts: NAME-K for each kernel K
[script]
kernels:
    fake uname 'echo "${UNAME:-1.0-1.x86_64}"'
    fake skopeo 'if [[ $1 == inspect ]]; then [[ $* != *"${MISSING:-:none}"* ]] || exit 1; echo "$* ${NEW:-}"; exit; fi
    for a; do [[ $a != dir:* ]] || { d=${a#dir:}; mkdir -p "$d" && echo "{\"layers\":[{\"digest\":\"sha256:ab\"}]}" > "$d/manifest.json" && : > "$d/ab"; }; done'
    fake systemd-sysext '[[ $1 != status ]] || echo "[{\"hierarchy\":\"/usr\",\"extensions\":[\"${MERGED:-nvidia-1.0-1.x86_64}\"]}]"; exit "${EXT_RC:-0}"'
    nv() { printf '[sysext.nvidia]\nimage = "ghcr.io/a/nvidia:{kernel}"\nkey = "%s"\nkernel = true\ncheck = "touch %s"\n' "$tmp/k.pub" "$tmp/checked" | config; }
    ln_of() { readlink "$ext/nvidia-$1.raw" 2> /dev/null | sed "s|^$tmp/root||; s|/[0-9a-f]*/nvidia|/D/nvidia|"; }
    state=$tmp/root/var/lib/stowah/sysext
    fresh
    nv
    ok "kernel = true: the config is taken" 0 "$(run check)"
    while IFS= read -r bad; do
        printf '%b' "$bad" | config
        ok "kernel refused: $bad" 1 "$(run check)"
    done << BAD
    [sysext.n]\nimage = "ghcr.io/a/n:main"\nkey = "/k"\nkernel = true
    [sysext.n]\nimage = "ghcr.io/a/n-{kernel}:1"\nkey = "/k"\nkernel = true
    [sysext.n]\nimage = "ghcr.io/a/n:{kernel}"\nkey = "/k"
    [sysext.n]\nsysupdate = "n"\nkernel = true
    [sysext.n]\nimage = "ghcr.io/a/n:{kernel}"\nkey = "/k"\nkernel = "yes"
    [confext.n]\nimage = "ghcr.io/a/n:{kernel}"\nkey = "/k"\nkernel = true
    [sysext.n.x]\nimage = "ghcr.io/a/n:{kernel}"\nkey = "/k"\nkernel = true
    [sysext.n]\nimage = "ghcr.io/{kernel}/n:{kernel}"\nkey = "/k"\nkernel = true
    [sysext.n]\nimage = "ghcr.io/a/n:{kernel}"\nkey = "/k"\nkernel = true\n[sysext.n-open]\nimage = "ghcr.io/a/o:1"\nkey = "/k"
    BAD
    fresh
    nv
    ok "sync: the running kernel's, merged & checked" "0 /var/lib/stowah/sysext/nvidia-1.0-1.x86_64/D/nvidia-1.0-1.x86_64.raw 1 yes" "$(run sync) $(ln_of 1.0-1.x86_64) $(did 'skopeo inspect --raw docker://ghcr.io/a/nvidia:1.0-1.x86_64') $([[ -e $tmp/checked ]] && echo yes)"
    ok "mounted twice, for the policy & to read SYSEXT_LEVEL=K" 2 "$(did 'systemd-dissect.* --mount --read-only .*/nvidia-1.0-1.x86_64/[0-9a-f]*/new')"
    rm -f "$tmp/checked"
    : > "$LOG"
    ok "fetch --kernel K: put in place, not merged, not checked" "0 /var/lib/stowah/sysext/nvidia-2.0-1.x86_64/D/nvidia-2.0-1.x86_64.raw 0 no" "$(run fetch --kernel 2.0-1.x86_64 sysext.nvidia) $(ln_of 2.0-1.x86_64) $(did 'systemd-sysext refresh') $([[ -e $tmp/checked ]] && echo yes || echo no)"
    ok "the running kernel's is left as it was" "/var/lib/stowah/sysext/nvidia-1.0-1.x86_64/D/nvidia-1.0-1.x86_64.raw" "$(ln_of 1.0-1.x86_64)"
    : > "$LOG"
    ok "fetch again: nothing to do" "0 0 0 1" "$(run fetch --kernel=2.0-1.x86_64) $(did 'skopeo copy') $(did 'systemd-sysext refresh') $(grep -c 'up to date for kernel 2.0-1.x86_64' "$tmp/out")"
    ok "status: a line for each kernel" "sysext.nvidia (1.0-1.x86_64) merged|sysext.nvidia (2.0-1.x86_64) waits" "$(
        run status > /dev/null
        sed -E 's/ +[0-9a-f]{12},? ?/ /; s/^(.*\)) $/\1 merged/; s/ waits for that kernel/ waits/; s/ +/ /' "$tmp/out" | paste -sd '|'
    )"
    ok "the tag for a kernel is missing: fails, nothing put in place" "1 no" "$(MISSING=nvidia:3.0 run fetch --kernel 3.0-1.x86_64 sysext.nvidia) $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no)"
    ok "& says so" 1 "$(grep -c 'is there an image for kernel 3.0-1.x86_64' "$tmp/out")"
    ok "the wrong SYSEXT_LEVEL: refused" "1 no" "$(LEVEL=SYSEXT_LEVEL=9 run fetch --kernel 3.0-1.x86_64) $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no)"
    ok "refused under the image policy: nothing put in place" "1 no" "$(DISSECT_RC=1 POLICY=root=signed+absent run fetch --kernel 3.0-1.x86_64) $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no)"
    : > "$LOG"
    ok "fetch for the running kernel is sync" "0 1" "$(NEW=2 run fetch --kernel 1.0-1.x86_64 sysext.nvidia) $(did 'systemd-sysext refresh')"
    live=$ext/nvidia-1.0-1.x86_64.raw
    previous=$state/nvidia-1.0-1.x86_64/previous
    before="$(readlink "$live") $(readlink "$previous")"
    fake sync '[[ $* != "-f "*".raw" ]]'
    ok "failed flush restores both links" "1 $before" "$(NEW=3 run sync) $(readlink "$live") $(readlink "$previous")"
    ok "failed first flush leaves no link" "1 no" "$(run fetch --kernel 3.0-1.x86_64) $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no)"
    rm "$tmp/bin/sync"
    ok "fetch is for kernel-bound sysexts only" 1 "$(
        printf '[sysext.f]\nimage = "ghcr.io/a/f:1"\nkey = "%s"\n' "$tmp/k.pub" >> "$tmp/root/etc/stowah/config.toml"
        run fetch --kernel 2.0-1.x86_64 sysext.f
    )"
    ok "--kernel is for fetch only" 1 "$(run sync --kernel 2.0-1.x86_64)"
    ok "--kernel must be a kernel's version" 1 "$(run fetch --kernel ../x)"

# Of those, which kernels' stay
[script]
prune:
    # prune: the running kernel's & the one fetched last of the others
    touch -d '-2 hour' "$state/nvidia-2.0-1.x86_64/fetched"
    ok "a third kernel: the running one's & the two fetched last stay" "0 yes yes yes" "$(run fetch --kernel 3.0-1.x86_64) $([[ -L $ext/nvidia-1.0-1.x86_64.raw ]] && echo yes || echo no) $([[ -L $ext/nvidia-2.0-1.x86_64.raw ]] && echo yes || echo no) $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no)"
    touch -d '-1 hour' "$state/nvidia-3.0-1.x86_64/fetched"
    ok "a fourth: the other fetched first goes, link & versions" "0 no no yes yes yes" "$(run fetch --kernel 4.0-1.x86_64) $([[ -L $ext/nvidia-2.0-1.x86_64.raw ]] && echo yes || echo no) $([[ -d $state/nvidia-2.0-1.x86_64 ]] && echo yes || echo no) $([[ -L $ext/nvidia-1.0-1.x86_64.raw ]] && echo yes || echo no) $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no) $([[ -L $ext/nvidia-4.0-1.x86_64.raw ]] && echo yes || echo no)"
    # booted into 3.0: 1.0, synced last, is the one to go back to; another item's NAME-* is not this one's
    mkdir -p "$state/nvidia-open-1.0" && echo sysext.nvidia-open > "$state/nvidia-open-1.0/item" && ln -sfn "$state/nvidia-open-1.0/x/nvidia-open-1.0.raw" "$ext/nvidia-open-1.0.raw"
    ok "after a reboot into the next kernel: it & the one before stay" "0 yes yes" "$(UNAME=3.0-1.x86_64 MERGED=nvidia-3.0-1.x86_64 run sync sysext.nvidia) $([[ -L $ext/nvidia-1.0-1.x86_64.raw ]] && echo yes) $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes)"
    ok "another item whose name starts the same is left alone" "yes yes" "$([[ -d $state/nvidia-open-1.0 ]] && echo yes) $([[ -L $ext/nvidia-open-1.0.raw ]] && echo yes)"
    # the boot loader starts 3.0 & 4.0: 1.0, though synced last, goes, & 4.0 stays
    mkdir -p "$tmp/esp/EFI/Linux/bootc" && echo 3.0-1.x86_64 > "$tmp/esp/EFI/Linux/bootc/a.efi" && echo 4.0-1.x86_64 > "$tmp/esp/EFI/Linux/bootc/b.efi"
    ok "with the boot loader's kernels: theirs stay & the rest go" "0 no yes yes" "$(ESP=$tmp/esp UNAME=3.0-1.x86_64 MERGED=nvidia-3.0-1.x86_64 run sync sysext.nvidia) $([[ -L $ext/nvidia-1.0-1.x86_64.raw ]] && echo yes || echo no) $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no) $([[ -L $ext/nvidia-4.0-1.x86_64.raw ]] && echo yes || echo no)"
    # 4.0 is started by an entry that does not say so
    rm "$tmp/esp/EFI/Linux/bootc/b.efi" && mkdir -p "$tmp/esp/loader/entries"
    echo 'linux /EFI/Linux/bootc_composefs-abc/vmlinuz' > "$tmp/esp/loader/entries/b.conf"
    ok "an entry whose kernel cannot be told: none goes for it" "0 yes" "$(ESP=$tmp/esp UNAME=3.0-1.x86_64 MERGED=nvidia-3.0-1.x86_64 run sync sysext.nvidia) $([[ -L $ext/nvidia-4.0-1.x86_64.raw ]] && echo yes || echo no)"

# A running kernel with an odd name, & a fetch while another run is in progress
[script]
odd-kernels:
    # a running kernel that cannot be one (Debian's '+') stops only the kernel-bound items
    fresh
    nv
    printf '[sysext.f]\nimage = "ghcr.io/a/f:1"\nkey = "%s"\n' "$tmp/k.pub" >> "$tmp/root/etc/stowah/config.toml"
    ok "uname with '+': check & status work" "0 0" "$(UNAME=6.12.48+deb13-amd64 run check) $(UNAME=6.12.48+deb13-amd64 run status)"
    ok "sync: the kernel-bound item fails, said, the other is synced" "1 1 1" "$(UNAME=6.12.48+deb13-amd64 MERGED=f run sync) $(grep -c "'6.12.48+deb13-amd64' cannot be a kernel-bound sysext's kernel" "$tmp/out") $(grep -c 'sysext.f: now' "$tmp/out")"
    ok "fetch for such a kernel is refused" 1 "$(run fetch --kernel 6.12.48+deb13-amd64)"
    ok "an empty --kernel= is refused" "1 1" "$(run fetch --kernel=) $(grep -c 'needs a kernel' "$tmp/out")"
    ok "a kernel in capitals is refused" 1 "$(run fetch --kernel 6.1.0-1.FC45)"
    # fetch waits for a run in progress; sync does not
    fresh
    nv
    mkdir -p "$tmp/root/var/lib/stowah"
    (
        flock 9
        sleep 2
    ) 9> "$tmp/root/var/lib/stowah/sync.lock" &
    sleep 0.5
    ok "sync does not wait for another run" 1 "$(run sync)"
    (sleep 0.5 && sed -i 's/nvidia:/other:/' "$tmp/root/etc/stowah/config.toml") &
    : > "$LOG"
    ok "fetch does, & goes by the config that run left" "0 1" "$(run fetch --kernel 2.0-1.x86_64) $(did 'skopeo inspect .*/other:')"
    wait

# With --trust-root an image is linked only if this machine & the next OS both take it
[script]
trust-root:
    fake systemd-analyze 'for a; do [[ $a != --root=* || ! -e ${a#--root=}/policy ]] || { printf "[SysExt]\nImagePolicy=%s\n" "$(cat "${a#--root=}/policy")"; exit 0; }; done; exit 0'
    here=root=signed+absent there=root=signed+absent:usr=signed+absent
    fresh
    nv
    echo "$here" > "$tmp/root/policy"
    rm -rf "$tmp/next" && mkdir -p "$tmp/next/usr/lib/verity.d" && echo "$there" > "$tmp/next/policy"
    export STOWAH_TRUST_OWNER
    STOWAH_TRUST_OWNER=$(id -u)
    MERGED=nvidia-1.0-1.x86_64 run sync > /dev/null
    : > "$LOG"
    ok "--trust-root: taken by both, linked" "0 yes 2 1 4" "$(run fetch --kernel 2.0-1.x86_64 --trust-root "$tmp/next") $([[ -L $ext/nvidia-2.0-1.x86_64.raw ]] && echo yes) $(did "systemd-dissect --image-policy=$here --mount --read-only .*/nvidia-2.0-1.x86_64/[0-9a-f]*/new") $(did "systemd-dissect --image-policy=$there --mount --read-only .*/nvidia-2.0-1.x86_64/[0-9a-f]*/new") $(did "mount --bind -o ro .*/certs $tmp/root/usr/lib/verity.d")"
    ok "signed only for the next OS: refused, nothing linked, & said to roll the trust" "1 no 1" "$(REFUSE_POLICY=$here run fetch --kernel 3.0-1.x86_64 --trust-root "$tmp/next") $([[ -e $ext/nvidia-3.0-1.x86_64.raw || -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no) $(grep -c 'roll the trust first' "$tmp/out")"
    ok "refused by the next OS: nothing linked" "1 no" "$(REFUSE_POLICY=$there run fetch --kernel 3.0-1.x86_64 --trust-root "$tmp/next") $([[ -L $ext/nvidia-3.0-1.x86_64.raw ]] && echo yes || echo no)"
    ok "fetched before, refused by the next OS now: fails" 1 "$(REFUSE_POLICY=$there REFUSE_FOR='*/nvidia-2.0-1.x86_64/*' run fetch --kernel 2.0-1.x86_64 --trust-root "$tmp/next")"
    ok "the running kernel's, refused by the next OS: fails, as that boot dissects it too" "1 1" "$(REFUSE_POLICY=$there REFUSE_FOR='*/nvidia-1.0-1.x86_64/*' run fetch --kernel 3.0-1.x86_64 --trust-root "$tmp/next") $(grep -c 'kept for kernel 1.0-1.x86_64 is refused by' "$tmp/out")"
    mkdir -p "$tmp/bare"
    : > "$LOG"
    ok "a trust root with no verity.d: no certificate is trusted there" "0 6" "$(run fetch --kernel 4.0-1.x86_64 --trust-root "$tmp/bare") $(did "mount --bind -o ro .*/certs $tmp/root/usr/lib/verity.d")"
    # a kept link this machine refuses now is unlinked at sync, & recorded
    # a check of what is kept that cannot run, or a refusal that does not come again, unlinks nothing
    ok "sync: the check of what is kept cannot run: kept, said, the run fails" "1 yes 1" "$(UNSHARE_RC=1 MERGED=nvidia-1.0-1.x86_64 run sync) $([[ -L $ext/nvidia-2.0-1.x86_64.raw ]] && echo yes) $(grep -c 'kept for kernel 2.0-1.x86_64 could not be checked' "$tmp/out")"
    ok "sync: a check that hangs is stopped: kept" "1 yes" "$(HANG=1 STOWAH_DISSECT_TIMEOUT=1 REFUSE='*/nvidia-2.0-1.x86_64/*' MERGED=nvidia-1.0-1.x86_64 run sync) $([[ -L $ext/nvidia-2.0-1.x86_64.raw ]] && echo yes)"
    ok "sync: a check that hangs says it timed out" "1" "$(grep -c 'systemd-dissect timed out after 1s' "$tmp/out")"
    ok "sync: a loop device that fails, not a refusal: kept" "1 yes" "$(REFUSE='*/nvidia-2.0-1.x86_64/*' REFUSE_MSG='<27>Failed to set up loopback device for x: No such device or address' MERGED=nvidia-1.0-1.x86_64 run sync) $([[ -L $ext/nvidia-2.0-1.x86_64.raw ]] && echo yes)"
    rm -f "$tmp/flake"
    ok "sync: refused once, not again: kept" "0 yes" "$(FLAKY=$tmp/flake MERGED=nvidia-1.0-1.x86_64 run sync) $([[ -L $ext/nvidia-2.0-1.x86_64.raw ]] && echo yes)"
    chmod a-w "$ext"
    ok "sync: refused, but it cannot be unlinked: fails, & does not say it was" "1 0" "$(REFUSE='*/nvidia-2.0-1.x86_64/*' MERGED=nvidia-1.0-1.x86_64 run sync) $(grep -c UNLINKED "$tmp/out")"
    chmod u+w "$ext"
    ok "sync: a kept image this machine refuses is unlinked, the run goes on" "0 no 1" "$(REFUSE='*/nvidia-2.0-1.x86_64/*' MERGED=nvidia-1.0-1.x86_64 run sync) $([[ -L $ext/nvidia-2.0-1.x86_64.raw ]] && echo yes || echo no) $(grep -c 'UNLINKED what was kept for kernel 2.0-1.x86_64' "$tmp/out")"
    ok "& status says so" 1 "$(
        MERGED=nvidia-1.0-1.x86_64 run status > /dev/null
        grep -c '(2.0-1.x86_64) *UNLINKED' "$tmp/out"
    )"
    # the root hash its signature signs pins the mounts
    fake sfdisk 'echo "{\"partitiontable\":{\"sectorsize\":512,\"partitions\":[{\"start\":0,\"size\":1}]}}"'
    fake skopeo 'if [[ $1 == inspect ]]; then echo "$* ${NEW:-}"; exit; fi
    for a; do [[ $a != dir:* ]] || { d=${a#dir:}; mkdir -p "$d" && echo "{\"layers\":[{\"digest\":\"sha256:ab\"}]}" > "$d/manifest.json" && printf "%s" "${SIGJSON:-}" > "$d/ab"; }; done'
    h=$(printf 'ab%.0s' {1..32})
    : > "$LOG"
    ok "mounts pinned to the signed root hash" "0 5" "$(SIGJSON="{\"rootHash\":\"$h\"}" run fetch --kernel 5.0-1.x86_64 --trust-root "$tmp/next") $(did "systemd-dissect .*--root-hash=$h --mount")"
    rm "$tmp/bin/sfdisk"
    # what is trusted must be root's, & the new OS's own
    ok "--trust-root owned by another: refused" "1 1" "$(STOWAH_TRUST_OWNER=0 run fetch --kernel 2.0-1.x86_64 --trust-root "$tmp/next") $(grep -c "must be root's" "$tmp/out")"
    install -d -m 0775 "$tmp/gw"
    ok "one that others can write: refused" 1 "$(run fetch --kernel 2.0-1.x86_64 --trust-root "$tmp/gw")"
    mkdir -p "$tmp/esc/usr/lib" && ln -s /usr/lib "$tmp/esc/usr/lib/verity.d"
    ok "a verity.d that leads out of it: refused" "1 1" "$(run fetch --kernel 2.0-1.x86_64 --trust-root "$tmp/esc") $(grep -c 'leads out of' "$tmp/out")"
    mkdir -p "$tmp/lnk/usr/lib/verity.d" && ln -s /etc/hostname "$tmp/lnk/usr/lib/verity.d/a.crt"
    ok "a verity.d holding links: refused" 1 "$(run fetch --kernel 2.0-1.x86_64 --trust-root "$tmp/lnk")"
    mkdir -p "$tmp/root/etc/systemd/sysext.conf.d" && printf '[SysExt]\nImagePolicy=root=signed+absent\n' > "$tmp/root/etc/systemd/sysext.conf.d/x.conf"
    ok "this machine's policy in /etc, which the new OS's /etc has not: refused" "1 1" "$(run fetch --kernel 2.0-1.x86_64 --trust-root "$tmp/next") $(grep -c 'sets its image policy in /etc/systemd/sysext.conf.d/x.conf' "$tmp/out")"
    rm -r "$tmp/root/etc/systemd"
    ok "--trust-root is for fetch, for another kernel, a full path" "1 1 1" "$(run sync --trust-root "$tmp/next") $(run fetch --kernel 1.0-1.x86_64 --trust-root "$tmp/next") $(run fetch --kernel 2.0-1.x86_64 --trust-root next)"
    unset STOWAH_TRUST_OWNER

# What a refused fetch leaves behind
[script]
leftovers:
    # a fetch that was refused leaves no versions behind, once another is put in place
    fresh
    nv
    run sync > /dev/null
    ok "a refused fetch keeps its download for now" "1 yes" "$(REFUSE='*/nvidia-6.0-1.x86_64/*' run fetch --kernel 6.0-1.x86_64) $([[ -d $state/nvidia-6.0-1.x86_64 ]] && echo yes)"
    ok "the next fetch that is put in place removes it" "0 no" "$(run fetch --kernel 7.0-1.x86_64) $([[ -d $state/nvidia-6.0-1.x86_64 ]] && echo yes || echo no)"
    # another item's versions, whose name starts the same, are never cleared as an attempt
    mkdir -p "$state/nvidia-tools/abc" && echo abc > "$state/nvidia-tools/rejected" && ln -sfn abc "$state/nvidia-tools/previous"
    ok "a refused fetch, then one put in place: nvidia-tools' versions stay" "1 0 yes yes yes" "$(REFUSE='*/nvidia-8.0-1.x86_64/*' run fetch --kernel 8.0-1.x86_64) $(run fetch --kernel 9.0-1.x86_64) $([[ -d $state/nvidia-tools/abc ]] && echo yes) $([[ -f $state/nvidia-tools/rejected ]] && echo yes) $([[ -L $state/nvidia-tools/previous ]] && echo yes)"
    # a held-back version still fails the run when what is kept could not be checked
    d=$(echo "inspect --raw docker://ghcr.io/a/nvidia:1.0-1.x86_64 held" | sha256sum | cut -d' ' -f1)
    echo "$d" >> "$state/nvidia-1.0-1.x86_64/rejected"
    ok "held back, & what is kept could not be checked: fails" "1 1" "$(NEW=held UNSHARE_RC=1 run sync) $(grep -c 'holding back' "$tmp/out")"

# The config's place, & a confext that ships it
[script]
config-place:
    fresh
    fake flatpak 'case $1 in remotes) echo flathub ;; esac'
    printf '[flatpak.a]\napp = "org.example.A"\n' > "$tmp/root/etc/stowah.toml"
    ok "/etc/stowah.toml alone is not read: as with no config" "1 0 1" "$(run sync) $(did 'flatpak install') $(grep -c 'cannot read config .*/usr/lib/stowah/stowah.toml' "$tmp/out")"
    rm "$tmp/root/etc/stowah.toml"
    # merging the confext's new version adds an item to the config: done in the same run
    fake skopeo 'if [[ $1 == inspect ]]; then echo "manifest ${NEW:-}"; exit; fi
    for a; do [[ $a != dir:* ]] || { d=${a#dir:}; mkdir -p "$d" && echo "{\"layers\":[{\"digest\":\"sha256:ab\"}]}" > "$d/manifest.json" && : > "$d/ab"; }; done'
    fake systemd-dissect 'm=${*: -1}; [[ $1 != --umount ]] || { rm -rf "${m:?}/etc" "${m:?}/usr"; exit; }
    [[ " $* " != *" --mount "* ]] || { mkdir -p "$m/usr" "$m/etc/extension-release.d" && echo ID=_any > "$m/etc/extension-release.d/extension-release.host"; }'
    fake systemd-confext 'c=$STOWAH_ROOT/etc/stowah/config.toml
    [[ $1 != refresh ]] || grep -q flatpak.c "$c" || printf "[flatpak.c]\napp = \"org.example.C\"\n" >> "$c"
    [[ $1 != status ]] || echo "[{\"hierarchy\":\"/etc\",\"extensions\":[\"host\"]}]"'
    {
        printf '[flatpak.b]\napp = "org.example.B"\n'
        printf '[confext.host]\nimage = "ghcr.io/a/host:1"\nkey = "%s"\n' "$tmp/k.pub"
    } | config
    : > "$LOG"
    ok "a confext that changes the config: the new item is done in the same run" "0 1 1 1" "$(run sync) $(grep -c 'confext.host: now' "$tmp/out") $(grep -c 'config.toml changed: reading it again' "$tmp/out") $(did 'flatpak install .* org.example.C')"
    ok "& the confext before the flatpak listed above it" "confext.host flatpak.b" "$(grep -oE '(confext.host: now|flatpak.b: up to date)' "$tmp/out" | cut -d: -f1 | paste -sd ' ')"
    : > "$LOG"
    ok "the next run reads it once" "0 0 1" "$(run sync) $(grep -c 'reading it again' "$tmp/out") $(did 'flatpak install .* org.example.C')"
    # a confext that puts /etc/stowah/config.toml in place, where only /usr/lib's was: that file is read in the same run
    fake systemd-confext 'c=$STOWAH_ROOT/etc/stowah/config.toml
    [[ $1 != refresh ]] || [[ -e $c ]] || printf "[flatpak.e]\napp = \"org.example.E\"\n" > "$c"
    [[ $1 != status ]] || echo "[{\"hierarchy\":\"/etc\",\"extensions\":[\"host\"]}]"'
    saved=$(< "$tmp/root/etc/stowah/config.toml")
    mkdir -p "$tmp/root/usr/lib/stowah"
    printf '[confext.host]\nimage = "ghcr.io/a/host:1"\nkey = "%s"\n' "$tmp/k.pub" > "$tmp/root/usr/lib/stowah/stowah.toml"
    rm "$tmp/root/etc/stowah/config.toml"
    : > "$LOG"
    ok "a confext that ships /etc/stowah/config.toml: read in the same run" "0 1 1" "$(NEW=3 run sync) $(grep -c 'config.toml changed: reading it again' "$tmp/out") $(did 'flatpak install .* org.example.E')"
    rm -r "$tmp/root/usr/lib/stowah"
    printf '%s\n' "$saved" | config
    fake systemd-confext 'c=$STOWAH_ROOT/etc/stowah/config.toml
    [[ $1 != refresh ]] || echo "[nope.x]" >> "$c"
    [[ $1 != status ]] || echo "[{\"hierarchy\":\"/etc\",\"extensions\":[\"host\"]}]"'
    : > "$LOG"
    ok "one that breaks the config: fails, the rest done as before" "1 1 1" "$(NEW=2 run sync) $(grep -c 'is not valid now' "$tmp/out") $(did 'flatpak install .* org.example.C')"
    # a version whose config this stowah cannot read: in /etc only while that version is on trial
    fake systemd-confext 'c=$STOWAH_ROOT/etc/stowah/config.toml
    [[ $1 != refresh ]] || sed -i /nope/d "$c"
    [[ $1 != refresh || ! -L $STOWAH_ROOT/run/confexts/host.raw ]] || printf "%b" "${BRINGS:-}" >> "$c"
    [[ $1 != status ]] || echo "[{\"hierarchy\":\"/etc\",\"extensions\":[\"host\"]}]"'
    printf '%s\n' "$saved" | config
    ok "one whose config this stowah cannot read is not kept" "1 1 0" "$(BRINGS='[nope.x]\n' NEW=4 run sync) $(grep -c 'cannot read its own config' "$tmp/out") $(grep -c 'nope' "$tmp/root/etc/stowah/config.toml")"
    ok "nor held back: it, or a mended one, goes in as soon as it can be read" "0 1" "$(NEW=4 run sync) $(grep -c 'confext.host: now' "$tmp/out")"
