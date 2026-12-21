#!/usr/bin/env bash
# The extension path for real: signed artifacts from a registry, merged by systemd.
# Runs inside the container `just test-system` starts, never on a real machine.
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
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"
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

# publish KIND NAME TEXT [KEY|none] [label|nolabel] [release-name]
publish() {
    local kind=$1 name=$2 key=${4:-good} label=(-xattrs-exclude '^security.selinux' -xattrs-add security.selinux=system_u:object_r:etc_t:s0) t dir rel
    [[ ${5:-label} == label ]] || label=(-xattrs-exclude '^security.selinux')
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
mkdir -p /etc/systemd/confext.conf.d
printf '[ConfExt]\nMutable=yes\n' > /etc/systemd/confext.conf.d/60-mutable.conf # as the README says

{
    item confext net
    echo 'check = "cp /etc/net.txt /run/loaded; ! grep -q broken /etc/net.txt"'
    item sysext tool
} > /etc/stowah.toml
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
publish confext net evil bad
ok "wrong key refused" "1 three" "$(run sync) $(etc)"
publish confext net evil none
ok "unsigned refused" "1 three" "$(run sync) $(etc)"
publish confext net evil good label other
ok "wrong release file refused" "1 three" "$(run sync) $(etc)"
if grep -qw selinuxfs /proc/filesystems; then
    publish confext net evil good nolabel
    ok "unlabelled refused" "1 three" "$(run sync) $(etc)"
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
item sysext mine >> /etc/stowah.toml
publish sysext mine m
echo x > /var/lib/extensions/mine.raw
ok "someone else's image is left alone" "1 x" "$(run sync sysext.mine) $(cat /var/lib/extensions/mine.raw)"
rm /var/lib/extensions/mine.raw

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

sed -i 's/^check = .*/check = "sleep 60"/' /etc/stowah.toml
publish confext net slow
setsid stowah sync confext.net > /dev/null 2>&1 &
for _ in {1..100}; do
    [[ $(etc) == slow ]] && break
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
sed -i 's/^check = .*/check = "true"/' /etc/stowah.toml
ok "then installs it" "0 slow" "$(run sync) $(etc)"

rm $confext
sed -i 's/^check = .*/check = "false"/' /etc/stowah.toml
run sync > /dev/null
ok "a failing check never deletes the only copy" yes "$([[ -s $(echo $state/*/net.raw | cut -d' ' -f1) ]] && echo yes)"
sed -i 's/^check = .*/check = "true"/' /etc/stowah.toml
ok "naming a rejected item tries it again" "0 slow" "$(run sync confext.net) $(etc)"

cp bad.pub /var/lib/keys/good.pub
ok "a new key is checked against what is installed" "1 slow" "$(run sync confext.net) $(etc)"
cp good.pub /var/lib/keys/good.pub
v=$(dirname "$(readlink $confext)")
: > "$v/net.raw"
ok "an empty file is fetched again" "0 yes" "$(run sync confext.net) $([[ -s $v/net.raw ]] && echo yes)"
ok "still leaves nothing behind" 0 "$(find /var/lib/stowah /run/confexts /run/extensions \( -name 'fetch.*' -o -name 'mnt.*' -o -name '*new' -o -name '*.raw' -path '/run/*' \) | wc -l)"

# --- the machine merges only images signed for a certificate it trusts ---
mkdir -p /etc/verity.d
printf '[ConfExt]\nImagePolicy=root=signed+absent\n' > /etc/systemd/confext.conf.d/70-signed.conf
rm -f $confext
item confext sig > /etc/stowah.toml
sig() { cat /etc/sig.txt 2> /dev/null || echo none; }
publish_signed sig one trusted
ok "an image signed for a trusted certificate merges" "0 one" "$(run sync) $(sig)"
publish_signed sig evil other
ok "one signed for another is refused before it is tried" "1 one" "$(run sync) $(sig)"
ok "by the image policy" 1 "$(grep -c 'under the image policy of this machine' out)"
ok "& the good one stays merged" 0 "$(stowah status confext.sig | grep -c 'NOT MERGED')"
cp other.crt /etc/verity.d/
ok "one trusted only in /etc/verity.d, which the boot has not, is refused" "1 one" "$(run sync) $(sig)"
ok "though systemd would merge it now" yes "$(mkdir -p m2 && systemd-dissect --image-policy=root=signed+absent --mount --read-only sig.raw m2 > /dev/null 2>&1 && systemd-dissect --umount m2 && echo yes)"
rm /etc/systemd/confext.conf.d/70-signed.conf /etc/verity.d/other.crt

systemd-confext unmerge > /dev/null 2>&1
systemd-sysext unmerge > /dev/null 2>&1
echo "system: $pass passed, $fail failed"
[[ $fail == 0 ]]
