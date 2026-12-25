set shell := ["bash", "-euo", "pipefail", "-c"]

scripts := "stowah tests/unit.sh tests/system.sh"

# The tools from lint/Containerfile, with this folder mounted & no network
tools := 'podman run --rm --network=none --security-opt label=disable -v "$PWD:/src" -w /src localhost/stowah-lint'

[private]
default:
    @just --list --unsorted

# Everything a pull request must pass
check: lint test test-system

# Find mistakes in the scripts, workflows & links between pages: takes seconds
lint: _tools
    @{{ tools }} shellcheck {{ scripts }}
    @{{ tools }} shfmt -d {{ scripts }}
    @{{ tools }} actionlint .github/workflows/*.yaml
    @{{ tools }} lychee -q --offline --include-fragments README.md
    @just --fmt --check
    @echo "lint: ok"

# Put the scripts & this file in the one format
fmt: _tools
    @{{ tools }} shfmt -w {{ scripts }}
    @just --fmt

# Run `just lint` before every commit, from now on
hooks:
    git config core.hooksPath .githooks

_tools:
    @podman build -q -t localhost/stowah-lint lint > /dev/null

# Fast tests, with every outside program faked
test:
    @podman build -q -t localhost/stowah-test-system --target system tests > /dev/null
    @podman run --rm --network=none --userns=keep-id --security-opt label=disable -v "$PWD:/src:ro" -w /src localhost/stowah-test-system tests/unit.sh

# Real signatures, registry & systemd, in a throwaway container: needs sudo
test-system:
    #!/usr/bin/env bash
    set -euo pipefail
    podman=(podman); [[ $(id -u) == 0 ]] || podman=(sudo podman)
    for target in system registry; do
        "${podman[@]}" build -q -t "localhost/stowah-test-$target" --target "$target" tests > /dev/null
    done
    n=stowah-test-$$
    trap 'for c in "$n-reg" "$n"; do "${podman[@]}" rm -f -t 2 -v "$c" > /dev/null || true; done' EXIT
    "${podman[@]}" run -d --name "$n" --privileged --systemd=always -v /dev:/dev -v "$PWD/stowah:/usr/bin/stowah:ro" \
        -v "$PWD/tests/system.sh:/system.sh:ro" -v /var/tmp -v /var/lib/extensions.mutable localhost/stowah-test-system > /dev/null
    "${podman[@]}" run -d --name "$n-reg" --network "container:$n" localhost/stowah-test-registry > /dev/null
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
