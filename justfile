set shell := ["bash", "-euo", "pipefail", "-c"]

scripts := "stowah tests/unit.sh tests/system.sh"
_pin := 'sed -nE "s/^FROM ([^ ]+) AS $1$/\1/p" "$2"'
pins := justfile_directory() / "tests/Containerfile"
shellcheck := shell(_pin, "shellcheck", pins)
shfmt := shell(_pin, "shfmt", pins)
registry := shell(_pin, "registry", pins)

[private]
default:
    @just --list --unsorted

# Everything a pull request must pass
ci: lint test test-system

# Check the scripts for mistakes & formatting
lint:
    podman run --rm --security-opt label=disable -v "$PWD:/src:ro" -w /src {{ shellcheck }} {{ scripts }}
    podman run --rm --security-opt label=disable -v "$PWD:/src:ro" -w /src {{ shfmt }} -d -i 4 -ci -sr {{ scripts }}

# Reformat the scripts
fmt:
    podman run --rm --security-opt label=disable -v "$PWD:/src" -w /src {{ shfmt }} -w -i 4 -ci -sr {{ scripts }}

# Fast tests, with every outside program faked
test:
    tests/unit.sh

# Real signatures, registry & systemd, in a throwaway privileged container
test-system:
    #!/usr/bin/env bash
    set -euo pipefail
    podman=(podman); [[ $(id -u) == 0 ]] || podman=(sudo podman)
    "${podman[@]}" build -q -t localhost/stowah-test --target system -f tests/Containerfile tests > /dev/null
    n=stowah-test-$$
    trap 'for c in "$n-reg" "$n"; do "${podman[@]}" rm -f -t 2 -v "$c" > /dev/null || true; done' EXIT
    "${podman[@]}" run -d --name "$n" --privileged --systemd=always -v /dev:/dev -v "$PWD/stowah:/usr/bin/stowah:ro" \
        -v "$PWD/tests/system.sh:/system.sh:ro" -v /var/tmp -v /var/lib/extensions.mutable localhost/stowah-test > /dev/null
    "${podman[@]}" run -d --name "$n-reg" --network "container:$n" {{ registry }} > /dev/null
    "${podman[@]}" exec "$n" systemctl is-system-running --wait > /dev/null || true
    "${podman[@]}" exec "$n" bash /system.sh

# Install to PREFIX
install prefix="/usr":
    install -Dm0755 stowah "{{ prefix }}/bin/stowah"
    install -Dm0644 -t "{{ prefix }}/lib/systemd/system" systemd/stowah.service systemd/stowah.timer

# Write a release's files: the script with its version set, & its units
release-assets tag dir:
    sed 's/^readonly VERSION=.*/readonly VERSION={{ trim_start_match(tag, "v") }}/' stowah > "{{ dir }}/stowah"
    grep -qx 'readonly VERSION={{ trim_start_match(tag, "v") }}' "{{ dir }}/stowah"
    cp systemd/stowah.service systemd/stowah.timer "{{ dir }}/"
