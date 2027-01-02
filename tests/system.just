# The extension path for real: signed artifacts from a registry, merged by systemd.

# A recipe here only prints itself: `just test-system` runs them all, from top to bottom, as one script, & each finds what those above it
# left. `join-tests`, in ../justfile, writes that script as it runs. It takes every recipe here but those with a _, so a new one needs
# only its place. sed leaves out the empty lines that just puts before it, & without [script] it prints itself too.
set script-interpreter := ["sed", "/./,$!d"]
set shell := ["printf", "%s\n"]
set default-list

# What all of them use
[script]
_helpers:
    set -uo pipefail
    [[ -e /run/.containerenv ]] || {
        echo "run this with: just test-system" >&2
        exit 1
    }
    pass=0 fail=0 work=$(mktemp -d /var/tmp/st.XXXXXX) reg=localhost:5000
    cd "$work" || exit 1
    mount --make-rshared / # as on a real boot; without it merges are invisible
    ok() { if [[ $2 == "$3" ]]; then
        pass=$((pass + 1))
        echo "ok   $1"
    else
        fail=$((fail + 1))
        printf 'FAIL %s (tests/system.just:%s)\n  want: %s\n  got:  %s\n' "$1" $((BASH_LINENO[0] - off)) "$2" "$3"
    fi; }
    run() {
        stowah "$@" > out 2>&1
        local rc=$?
        [[ $rc == 0 ]] || sed 's/^/     | /' out >&2
        echo $rc
    }

    printf '[[registry]]\nlocation = "%s"\ninsecure = true\n' $reg > /etc/containers/registries.conf.d/test.conf
    mkdir rd && printf 'docker:\n  %s:\n    use-sigstore-attachments: true\n' $reg > rd/r.yaml
    : > pw
    for k in good bad; do skopeo generate-sigstore-key --output-prefix $k --passphrase-file pw > /dev/null; done
    mkdir -p /var/lib/keys && cp good.pub /var/lib/keys/
    # verity certificates: one the machine ships in /usr, which a merged sysext makes read-only later, & one it does not
    for k in trusted other; do
        openssl req -quiet -new -x509 -newkey rsa:2048 -nodes -keyout $k.key -out $k.crt -days 1 -subj "/CN=$k" 2> /dev/null
    done
    mkdir -p /usr/lib/verity.d && cp trusted.crt /usr/lib/verity.d/

    # publish KIND NAME TEXT [KEY|none] [label|nolabel|unknown] [release-name]
    publish() {
        local kind=$1 name=$2 key=${4:-good} label=(-xattrs-exclude '^security.selinux' -xattrs-add security.selinux=system_u:object_r:etc_t:s0) t dir rel
        [[ ${5:-label} != nolabel ]] || label=(-xattrs-exclude '^security.selinux')
        [[ ${5:-label} != unknown ]] || label=(-xattrs-exclude '^security.selinux' -xattrs-add security.selinux=system_u:object_r:stowah_test_newer_t:s0)
        t=$(mktemp -d -p "$work")
        if [[ $kind == confext ]]; then dir=etc rel=etc/extension-release.d; else dir=usr/share rel=usr/lib/extension-release.d; fi
        mkdir -p "$t/$dir" "$t/$rel"
        echo "$3" > "$t/$dir/$name.txt"
        echo ID=_any > "$t/$rel/extension-release.${6:-$name}"
        rm -f "$name.raw"
        mksquashfs "$t" "$name.raw" -quiet -no-progress -all-root "${label[@]}" > /dev/null || exit 1
        push "$name" "$key"
    }
    # push NAME KEY|none: NAME.raw as a single-file artifact, signed by KEY
    push() {
        local name=$1 key=$2
        podman artifact rm "$reg/$name:main" > /dev/null 2>&1
        podman artifact add "$reg/$name:main" "$name.raw" > /dev/null && podman artifact push -q "$reg/$name:main" > /dev/null || exit 1
        [[ $key == none ]] || skopeo --insecure-policy --registries.d rd copy -q --sign-by-sigstore-private-key "$key.private" \
            --sign-passphrase-file pw "docker://$reg/$name:main" "docker://$reg/$name:main" || exit 1
    }
    # publish_signed NAME TEXT CERT: a confext as a disk image whose dm-verity root hash is signed for CERT
    publish_signed() {
        local name=$1 t d
        t=$(mktemp -d -p "$work") d=$(mktemp -d -p "$work")
        mkdir -p "$t/etc/extension-release.d"
        echo "$2" > "$t/etc/$name.txt"
        echo ID=_any > "$t/etc/extension-release.d/extension-release.$name"
        printf '%s\n' "[Partition]" "Type=root" "Format=erofs" "CopyFiles=/etc/" "Verity=data" "VerityMatchKey=root" "Minimize=best" > "$d/10.conf"
        printf '%s\n' "[Partition]" "Type=root-verity" "Verity=hash" "VerityMatchKey=root" "Minimize=best" > "$d/20.conf"
        printf '%s\n' "[Partition]" "Type=root-verity-sig" "Verity=signature" "VerityMatchKey=root" > "$d/30.conf"
        rm -f "$name.raw"
        SYSTEMD_REPART_MKFS_OPTIONS_EROFS="--file-contexts=/etc/selinux/targeted/contexts/files/file_contexts" systemd-repart \
            --empty=create --size=auto --dry-run=no --offline=yes --root="$t" --definitions="$d" \
            --private-key="$3.key" --certificate="$3.crt" "$name.raw" > /dev/null 2>&1 || exit 1
        push "$name" good
    }
    item() { printf '[%s.%s]\nimage = "%s/%s:main"\nkey = "/var/lib/keys/good.pub"\n' "$1" "$2" $reg "$2"; }
    # Every process of a session, as systemd does to a service: `timeout` has a group of its own.
    stop() {
        local p again=1
        while [[ -n $again ]]; do # until none is left that was started meanwhile
            again=""
            for p in /proc/[0-9]*; do
                [[ $(cut -d' ' -f6 "$p/stat" 2> /dev/null) == "$2" ]] && kill "-$1" "${p#/proc/}" 2> /dev/null && [[ $1 == KILL ]] && again=1
            done
            sleep 0.1
        done
    }
    etc() { cat /etc/net.txt 2> /dev/null || echo none; }

# Installs, updates, goes back if the check fails & leaves that version alone
[script]
updates:
    mkdir -p /etc/systemd/confext.conf.d /etc/stowah
    printf '[ConfExt]\nMutable=yes\n' > /etc/systemd/confext.conf.d/60-mutable.conf # as the README says

    {
        item confext net
        echo 'check = "cp /etc/net.txt /run/loaded; ! grep -q broken /etc/net.txt"'
        item sysext tool
    } > /etc/stowah/config.toml
    publish confext net one
    publish sysext tool t1
    ok "installs both" 0 "$(run sync)"
    ok "confext is live" one "$(etc)"
    ok "sysext is live" t1 "$(cat /usr/share/tool.txt)"
    ok "/etc is still writable" yes "$(touch /etc/w && echo yes)"
    run sync > /dev/null
    ok "again: nothing to do" 2 "$(grep -c 'up to date' out)"
    publish confext net two
    ok "updates" "0 two" "$(run sync) $(etc)"
    ok "rolls back" "0 one" "$(run rollback confext.net) $(etc)"
    ok "and stays back" "0 one" "$(run sync) $(etc)"
    publish confext net three
    ok "until a newer one" "0 three" "$(run sync) $(etc)"
    publish confext net broken
    ok "failed check goes back" "1 three" "$(run sync) $(etc)"
    ok "& loads the old settings again" three "$(< /run/loaded)"
    ok "and is not retried" "0 three" "$(run sync) $(etc)"

# Refuses what has the wrong key, no signature, no label, & leaves others' images alone
[script]
refused:
    publish confext net evil bad
    ok "wrong key refused" "1 three" "$(run sync) $(etc)"
    publish confext net evil none
    ok "unsigned refused" "1 three" "$(run sync) $(etc)"
    publish confext net evil good label other
    ok "wrong release file refused" "1 three" "$(run sync) $(etc)"
    if grep -qw selinuxfs /proc/filesystems; then
        publish confext net evil good nolabel
        ok "unlabelled refused" "1 three" "$(run sync) $(etc)"
        publish confext net evil good unknown
        ok "a label this policy does not know refused" "1 three" "$(run sync) $(etc)"
    else
        echo "skip unlabelled image: no SELinux here"
    fi
    publish confext net four
    ok "read-only /etc goes back" "1 three" "$(SYSTEMD_CONFEXT_MUTABLE_MODE=no run sync) $(
        systemd-confext refresh > /dev/null 2>&1
        etc
    )"
    ok "keeps only what it needs" yes "$([[ $(find /var/lib/stowah/confext/net -name '*.raw' | wc -l) -le 2 ]] && echo yes)"
    ok "leaves nothing behind" 0 "$(find /var/lib/stowah \( -name 'fetch.*' -o -name 'mnt.*' -o -name '*new' \) | wc -l)"
    item sysext mine >> /etc/stowah/config.toml
    publish sysext mine m
    echo x > /var/lib/extensions/mine.raw
    ok "someone else's image is left alone" "1 x" "$(run sync sysext.mine) $(cat /var/lib/extensions/mine.raw)"
    rm /var/lib/extensions/mine.raw

# What a broken machine looks like
[script]
broken:
    # --- what a broken or interrupted machine looks like ---
    confext=/var/lib/confexts/net.raw state=/var/lib/stowah/confext/net
    publish confext net five
    ok "recovers after trouble that was not the image's" "0 five" "$(run sync) $(etc)"
    systemd-confext unmerge > /dev/null 2>&1
    ok "status says not merged" 1 "$(stowah status confext.net | grep -c 'NOT MERGED')"
    ok "merges again when something unmerged it" "0 five" "$(run sync) $(etc)"
    : > /var/lib/extensions/junk.raw
    publish sysext tool t2
    ok "edits to /etc survive updates" yes "$([[ -e /etc/w ]] && echo yes)"
    ok "a bad neighbour fails the run" 1 "$(run sync sysext.tool)"
    rm /var/lib/extensions/junk.raw
    ok "and condemns nothing" "0 t2" "$(run sync) $(cat /usr/share/tool.txt)"

# What an interrupted machine looks like, & one whose files or key are gone
[script]
interrupted:
    sed -i 's/^check = .*/check = "cp \/etc\/net.txt \/run\/loaded; if grep -q slow \/run\/loaded; then sleep 60; fi"/' /etc/stowah/config.toml
    publish confext net slow
    setsid stowah sync confext.net > /dev/null 2>&1 &
    for _ in {1..100}; do
        [[ $(< /run/loaded) == slow ]] && break
        sleep 0.1
    done
    ok "on trial, the link used at boot is still the old one" "slow five" "$(etc) $(
        mkdir -p m
        systemd-dissect --mount --read-only $confext m > /dev/null 2>&1
        cat m/etc/net.txt
        systemd-dissect --umount m > /dev/null 2>&1
    )"
    stop TERM $!
    wait $! 2> /dev/null
    ok "stopped on trial: goes back" five "$(etc)"
    ok "stopped on trial: reloads the old settings" five "$(< /run/loaded)"
    setsid stowah sync confext.net > /dev/null 2>&1 &
    for _ in {1..100}; do
        [[ $(etc) == slow ]] && break
        sleep 0.1
    done
    stop KILL $!
    wait $! 2> /dev/null
    rm -rf /run/confexts
    systemd-confext refresh > /dev/null 2>&1 # what a reboot does
    ok "killed on trial, then rebooted: the old one" five "$(etc)"
    sed -i 's/^check = .*/check = "true"/' /etc/stowah/config.toml
    ok "then installs it" "0 slow" "$(run sync) $(etc)"

    rm $confext
    sed -i 's/^check = .*/check = "false"/' /etc/stowah/config.toml
    run sync > /dev/null
    ok "a failing check never deletes the only copy" yes "$([[ -s $(echo $state/*/net.raw | cut -d' ' -f1) ]] && echo yes)"
    sed -i 's/^check = .*/check = "true"/' /etc/stowah/config.toml
    ok "naming a rejected item tries it again" "0 slow" "$(run sync confext.net) $(etc)"

    cp bad.pub /var/lib/keys/good.pub
    ok "a new key is checked against what is installed" "1 slow" "$(run sync confext.net) $(etc)"
    cp good.pub /var/lib/keys/good.pub
    v=$(dirname "$(readlink $confext)")
    : > "$v/net.raw"
    ok "an empty file is fetched again" "0 yes" "$(run sync confext.net) $([[ -s $v/net.raw ]] && echo yes)"
    ok "still leaves nothing behind" 0 "$(find /var/lib/stowah /run/confexts /run/extensions \( -name 'fetch.*' -o -name 'mnt.*' -o -name '*new' -o -name '*.raw' -path '/run/*' \) | wc -l)"

# The machine merges only images signed for a certificate it trusts
[script]
certificates:
    mkdir -p /etc/verity.d
    printf '[ConfExt]\nImagePolicy=root=signed+absent\n' > /etc/systemd/confext.conf.d/70-signed.conf
    rm -f $confext
    item confext sig > /etc/stowah/config.toml
    sig() { cat /etc/sig.txt 2> /dev/null || echo none; }
    publish_signed sig one trusted
    ok "an image signed for a trusted certificate merges" "0 one" "$(run sync) $(sig)"
    publish_signed sig evil other
    ok "one signed for another is refused before it is tried" "1 one" "$(run sync) $(sig)"
    ok "by the image policy" 1 "$(grep -c 'under the image policy of this machine' out)"
    ok "& the good one stays merged" 0 "$(stowah status confext.sig | grep -c 'NOT MERGED')"
    cp other.crt /etc/verity.d/
    ok "one trusted only in the writable layer, which the boot has not, is refused" "1 one" "$(run sync) $(sig)"
    ok "though systemd would merge it now" yes "$(mkdir -p m2 && systemd-dissect --image-policy=root=signed+absent --mount --read-only sig.raw m2 > /dev/null 2>&1 && systemd-dissect --umount m2 && echo yes)"
    rm /etc/verity.d/other.crt

# Of those in /etc, only the ones on the disk count, as the next start sees no others
[script]
disk-certificates:
    # on_disk COMMAND...: with the disk's /etc, which a merged confext covers, in sight, as the README says
    on_disk() { unshare -m sh -c '[ "$(findmnt -nro SOURCE,FSTYPE --mountpoint /etc | tail -n1)" != "confext overlay" ] || umount -l /etc; "$@"' - "$@"; }
    restart() { # as a start does: nothing merged, then the confexts
        systemd-confext unmerge > /dev/null 2>&1
        systemd-confext refresh > /dev/null 2>&1
    }
    # what the tests wrote so far is in the writable layer: bring it to the /etc under it
    cp -aT /etc /var/tmp/etc && rm -r /var/tmp/etc/sig.txt /var/tmp/etc/extension-release.d
    systemd-confext unmerge > /dev/null 2>&1
    rm -rf /var/lib/extensions.mutable/etc
    cp -aT /var/tmp/etc /etc && cp other.crt /etc/verity.d/
    ok "on an /etc that is an overlay, which may not last, it is refused" "1 none" "$(run sync) $(sig)"
    # from here on /etc is a disk's, as on a real machine
    cp other.crt /var/tmp/etc/verity.d/ && mount --bind /var/tmp/etc /etc
    ok "a certificate on the disk, nothing merged: taken" "0 evil" "$(run sync) $(sig)"
    publish_signed sig two other
    ok "& with a confext merged" "0 two" "$(run sync) $(sig)"
    restart
    ok "& the next start merges it" two "$(sig)"
    on_disk rm /etc/verity.d/other.crt
    item sysext tool >> /etc/stowah/config.toml
    publish sysext tool t3
    ok "with it gone, what is installed stays merged, but the run fails; another item is updated" "1 two t3" "$(run sync) $(sig) $(cat /usr/share/tool.txt)"
    ok "& says that the next start would refuse it" "1 0" "$(grep -c 'confext.sig: THE NEXT START WOULD REFUSE' out) $(grep -c 'sig: up to date' out)"
    ok "as does status" 1 "$(stowah status | grep -c '^confext.sig .*WOULD REFUSE')"
    item confext sig > /etc/stowah/config.toml
    restart
    ok "without it, the start would not" none "$(sig)"
    publish_signed sig three other
    ok "nor does stowah take the next one" "1 none" "$(run sync) $(sig)"
    ok "& says no certificate fits, not that the check failed" "yes 0 0" "$(grep -q 'no certificate that counts there fits its signature' out && echo yes) $(grep -c 'does not count: /etc' out) $(grep -c 'the check itself failed' out)"
    cp other.key /etc/verity.d/other.crt
    head -c 999 /dev/urandom > /etc/verity.d/junk.crt
    ok "a private key & rubbish there are no certificates" "1 none" "$(run sync) $(sig)"
    cp trusted.crt /etc/verity.d/mine.crt
    ok "another certificate does not help" "1 none" "$(run sync) $(sig)"
    install -m 666 other.crt /etc/verity.d/other.crt
    ok "one others can write does not count" "1 none" "$(run sync) $(sig)"
    ok "& is named" "yes" "$(grep -q 'does not count: /etc/verity.d/other.crt\. If' out && echo yes)"
    chmod 644 /etc/verity.d/other.crt && chown 1 /etc/verity.d
    ok "nor does one in a folder that is not root's" "1 none" "$(run sync) $(sig)"
    ok "& the folder is named" "yes" "$(grep -q 'does not count: /etc/verity.d\. If' out && echo yes)"
    chown 0 /etc/verity.d
    ok "the right one counts, with rubbish beside it" "0 three" "$(run sync) $(sig)"
    # /etc's comes before the image's of the same name
    publish_signed sig four trusted
    ln -s /dev/null /etc/verity.d/trusted.crt
    on_disk ln -s /dev/null /etc/verity.d/trusted.crt
    on_disk rm /etc/verity.d/mine.crt
    ok "one of the image's that the disk's /etc hides does not count" "1 three" "$(run sync) $(sig)"
    ok "as systemd has it" no "$(on_disk systemd-dissect --image-policy=root=signed+absent --mount --read-only sig.raw m2 > /dev/null 2>&1 && echo yes || echo no)"
    systemd-confext unmerge > /dev/null 2>&1
    rm -rf /etc/verity.d /var/lib/extensions.mutable/etc/verity.d
    ok "with that gone, it does" "0 four" "$(run sync) $(sig)"
    rm /etc/systemd/confext.conf.d/70-signed.conf

# A kernel-bound sysext: the running kernel's merges, the next kernel's waits beside it
[script]
kernels:
    # The host's os-release says the running kernel, as a base that sets SYSEXT_LEVEL does; the images name the host's ID,
    # since systemd takes ID=_any as compatible with any level.
    k=$(uname -r) next=99.1.0-1.test
    host_id=$(sed -n 's/^ID=//p' /usr/lib/os-release | tr -d '"')
    osr=$(cat /etc/os-release)
    rm -f /etc/os-release && printf '%s\nSYSEXT_LEVEL=%s\n' "$osr" "$k" > /etc/os-release
    # publish_kernel K TEXT: drv for kernel K, at the tag K
    publish_kernel() {
        local t
        t=$(mktemp -d -p "$work")
        mkdir -p "$t/usr/share" "$t/usr/lib/extension-release.d"
        echo "$2" > "$t/usr/share/drv.txt"
        printf 'ID=%s\nSYSEXT_LEVEL=%s\n' "$host_id" "$1" > "$t/usr/lib/extension-release.d/extension-release.drv-$1"
        rm -f drv.raw
        mksquashfs "$t" drv.raw -quiet -no-progress -all-root -xattrs-exclude '^security.selinux' \
            -xattrs-add security.selinux=system_u:object_r:usr_t:s0 > /dev/null || exit 1
        podman artifact rm "$reg/drv:$1" > /dev/null 2>&1
        podman artifact add "$reg/drv:$1" drv.raw > /dev/null && podman artifact push -q "$reg/drv:$1" > /dev/null || exit 1
        skopeo --insecure-policy --registries.d rd copy -q --sign-by-sigstore-private-key good.private \
            --sign-passphrase-file pw "docker://$reg/drv:$1" "docker://$reg/drv:$1" || exit 1
    }
    printf '[sysext.drv]\nimage = "%s/drv:{kernel}"\nkey = "/var/lib/keys/good.pub"\nkernel = true\n' $reg > /etc/stowah/config.toml
    drv() { cat /usr/share/drv.txt 2> /dev/null || echo none; }
    merged() { systemd-sysext status --json=short | jq -r '[.[] | .extensions | arrays | .[]] | join(" ")'; }
    publish_kernel "$k" running
    ok "the running kernel's merges" "0 running" "$(run sync) $(drv)"
    publish_kernel "$next" next
    ok "the next kernel's is fetched" "0 yes" "$(run fetch --kernel $next sysext.drv) $([[ -L /var/lib/extensions/drv-$next.raw ]] && echo yes)"
    ok "but not merged" running "$(drv)"
    systemd-sysext refresh --always-refresh=yes > /dev/null 2>&1
    ok "a refresh, as at boot, leaves it out & keeps the running kernel's" "running no" "$(drv) $([[ " $(merged) " == *" drv-$next "* ]] && echo yes || echo no)"
    ok "status: both kernels" "2 1" "$(stowah status | grep -c '^sysext.drv (') $(stowah status | grep -c "($next) .*waits for that kernel")"
    ok "fetching again does nothing" "0 1" "$(run fetch --kernel $next) $(grep -c "up to date for kernel $next" out)"
    ok "a kernel with no image fails" "1 no" "$(run fetch --kernel 98.0-1.test) $([[ -e /var/lib/extensions/drv-98.0-1.test.raw ]] && echo yes || echo no)"

# Signed only: an image is linked only if this machine & the next OS (--trust-root) both take it
[script]
trust-root:
    publish_kernel_signed() { # K TEXT CERT: drv for kernel K as a disk image whose root hash is signed for CERT
        local t d
        t=$(mktemp -d -p "$work") d=$(mktemp -d -p "$work")
        mkdir -p "$t/usr/share" "$t/usr/lib/extension-release.d"
        echo "$2" > "$t/usr/share/drv.txt"
        printf 'ID=%s\nSYSEXT_LEVEL=%s\n' "$host_id" "$1" > "$t/usr/lib/extension-release.d/extension-release.drv-$1"
        printf '%s\n' "[Partition]" "Type=root" "Format=erofs" "CopyFiles=/usr/" "Verity=data" "VerityMatchKey=root" "Minimize=best" > "$d/10.conf"
        printf '%s\n' "[Partition]" "Type=root-verity" "Verity=hash" "VerityMatchKey=root" "Minimize=best" > "$d/20.conf"
        printf '%s\n' "[Partition]" "Type=root-verity-sig" "Verity=signature" "VerityMatchKey=root" > "$d/30.conf"
        rm -f drv.raw
        SYSTEMD_REPART_MKFS_OPTIONS_EROFS="--file-contexts=/etc/selinux/targeted/contexts/files/file_contexts" systemd-repart \
            --empty=create --size=auto --dry-run=no --offline=yes --root="$t" --definitions="$d" \
            --private-key="$3.key" --certificate="$3.crt" drv.raw > /dev/null 2>&1 || exit 1
        podman artifact rm "$reg/drv:$1" > /dev/null 2>&1
        podman artifact add "$reg/drv:$1" drv.raw > /dev/null && podman artifact push -q "$reg/drv:$1" > /dev/null || exit 1
        skopeo --insecure-policy --registries.d rd copy -q --sign-by-sigstore-private-key good.private \
            --sign-passphrase-file pw "docker://$reg/drv:$1" "docker://$reg/drv:$1" || exit 1
    }
    openssl req -quiet -new -x509 -newkey rsa:2048 -nodes -keyout both.key -out both.crt -days 1 -subj "/CN=both" 2> /dev/null
    systemd-sysext unmerge > /dev/null 2>&1 # /usr is writable again, as an OS image is built
    mkdir -p /usr/lib/systemd/sysext.conf.d
    printf '[SysExt]\nImagePolicy=root=signed+absent:usr=signed+absent\n' > /usr/lib/systemd/sysext.conf.d/60-signed.conf
    cp both.crt /usr/lib/verity.d/
    # what the earlier tests linked is unsigned, which this policy refuses: every merge would fail
    rm -f /var/lib/extensions/*.raw
    publish_kernel_signed "$k" running trusted
    ok "signed only, the running kernel's merges" "0 running" "$(run sync sysext.drv) $(drv)"
    mkdir -p next/usr/lib/verity.d next/etc
    cp trusted.crt other.crt both.crt next/usr/lib/verity.d/ # this OS's, which the running kernel's is signed for, too
    printf '[SysExt]\nImagePolicy=root=signed+absent:usr=signed+absent\n' > next/policy.conf
    mkdir -p next/usr/lib/systemd/sysext.conf.d && mv next/policy.conf next/usr/lib/systemd/sysext.conf.d/60-signed.conf
    publish_kernel_signed 97.0-1.test next-os both
    ok "--trust-root: signed for a certificate both trust: linked" "0 yes" "$(run fetch --kernel 97.0-1.test --trust-root "$work/next" sysext.drv) $([[ -L /var/lib/extensions/drv-97.0-1.test.raw ]] && echo yes)"
    ok "& the running kernel's stays merged" running "$(drv)"
    publish_kernel_signed 96.0-1.test next-only other
    ok "signed only for the next OS's certificate: refused, nothing linked" "1 no 1" "$(run fetch --kernel 96.0-1.test --trust-root "$work/next" sysext.drv) $([[ -e /var/lib/extensions/drv-96.0-1.test.raw || -L /var/lib/extensions/drv-96.0-1.test.raw ]] && echo yes || echo no) $(grep -c 'roll the trust first' out)"
    mkdir -p next2/usr/lib/verity.d && cp other.crt next2/usr/lib/verity.d/
    mkdir -p next2/usr/lib/systemd/sysext.conf.d && cp next/usr/lib/systemd/sysext.conf.d/60-signed.conf next2/usr/lib/systemd/sysext.conf.d/
    publish_kernel_signed 95.0-1.test this-only trusted
    ok "signed only for this OS's: refused by the next OS's policy, nothing linked" "1 no 1" "$(run fetch --kernel 95.0-1.test --trust-root "$work/next2" sysext.drv) $([[ -L /var/lib/extensions/drv-95.0-1.test.raw ]] && echo yes || echo no) $(grep -c "under the image policy of $work/next2" out)"
    ok "a refresh still merges, the linked one for 97 left out" "0 running" "$(
        systemd-sysext refresh --always-refresh=yes > /dev/null 2>&1
        echo $?
    ) $(drv)"
    # the kept image's partition really in use, by a program that holds it while systemd-dissect runs
    mkdir held && cat > held/systemd-dissect << 'HELD'
    #!/bin/bash
    raw=${*: -2:1}
    [[ " $* " == *" --mount "* && $raw == */drv-97.0-1.test.raw ]] || exec /usr/bin/systemd-dissect "$@"
    loop=$(losetup --find --show --partscan --read-only "$raw")
    for _ in {1..100}; do
        [[ -b ${loop}p1 ]] && break
        sleep 0.1
    done
    python3 -c 'import os, subprocess, sys
    os.open(sys.argv[1], os.O_RDONLY | os.O_EXCL)
    sys.exit(subprocess.call(sys.argv[2:]))' "${loop}p1" /usr/bin/systemd-dissect "${@:1:$#-2}" "$loop" "${@: -1}"
    rc=$?
    losetup --detach "$loop"
    exit $rc
    HELD
    chmod +x held/systemd-dissect
    ok "a busy device is no refusal: what is kept stays" "1 yes" "$(PATH=$work/held:$PATH run sync sysext.drv) $([[ -L /var/lib/extensions/drv-97.0-1.test.raw ]] && echo yes || echo no)"
    ok "& it was busy" yes "$(grep -q 'Failed to decrypt/set up image: Device or resource busy' out && grep -q 'kept for kernel 97.0-1.test could not be checked' out && echo yes)"
    # the machine stops trusting what a kept link is signed for: unlinked at the next sync, which goes on
    systemd-sysext unmerge > /dev/null 2>&1
    rm /usr/lib/verity.d/both.crt
    ok "a kept image this machine no longer takes is unlinked at sync" "0 no running" "$(run sync sysext.drv) $([[ -L /var/lib/extensions/drv-97.0-1.test.raw ]] && echo yes || echo no) $(drv)"
    ok "& status says so" 1 "$(stowah status sysext.drv | grep -c '(97.0-1.test) *UNLINKED')"
    # for a sysext a certificate in /etc counts if the disk's /etc & the merged one both have it
    systemd-confext refresh > /dev/null 2>&1
    mkdir -p /etc/verity.d && cp other.crt /etc/verity.d/
    publish_kernel_signed "$k" own other
    ok "a sysext signed for one only in the writable layer: refused" "1 running" "$(run sync sysext.drv) $(drv)"
    on_disk mkdir -p /etc/verity.d
    on_disk cp "$work/other.crt" /etc/verity.d/
    ok "for one on the disk too: merged" "0 own" "$(run sync sysext.drv) $(drv)"
    # no confext merged: whether the next start has that certificate cannot be told, which is no refusal
    publish_kernel_signed 94.0-1.test own-next other
    run fetch --kernel 94.0-1.test sysext.drv > /dev/null
    cp /etc/stowah/config.toml drv.toml # the writable layer has it, & goes too
    systemd-confext unmerge > /dev/null 2>&1
    ok "while no confext is merged: what is kept stays, & the run fails" "1 yes 1" "$(run sync -c "$work/drv.toml" sysext.drv) $([[ -L /var/lib/extensions/drv-94.0-1.test.raw ]] && echo yes || echo no) $(grep -c 'the version installed could not be checked' out)"
    systemd-confext refresh > /dev/null 2>&1
    ok "& with it merged again, all is well" 0 "$(run sync sysext.drv)"
    publish_kernel_signed "$k" own2 other
    rm /etc/verity.d/other.crt
    ok "for one the writable layer hides: refused" "1 own" "$(run sync sysext.drv) $(drv)"
    systemd-sysext unmerge > /dev/null 2>&1
    rm /usr/lib/systemd/sysext.conf.d/60-signed.conf
    rm -f /var/lib/extensions/drv-*.raw /etc/os-release
    printf '%s\n' "$osr" > /etc/os-release
    systemd-sysext refresh > /dev/null 2>&1

    systemd-confext unmerge > /dev/null 2>&1
    systemd-sysext unmerge > /dev/null 2>&1
