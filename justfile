set shell := ["bash", "-euo", "pipefail", "-c"]
set script-interpreter := ["bash", "-euo", "pipefail"]

# Run a command in the image of lint/Containerfile, with this folder mounted & no network
tools := 'podman run --rm --network=none --security-opt label=disable -v "$PWD:/src" -w /src localhost/stowah-lint'

# What `just test` checks: `just --list unit`
mod unit "tests/unit.just"

# What `just test-system` checks: `just --list system`
mod system "tests/system.just"

[private]
default:
    @just --list --unsorted

# Everything a pull request must pass
check: lint test test-system

# Find mistakes in every script & recipe, the workflows & the links between pages: takes seconds
lint: _tools
    @{{ tools }} bash -c 'shellcheck $(shfmt -f .)'
    @{{ tools }} bash -c 'shfmt -d . && for f in justfile tests/*.just; do just --fmt --check -f $f || exit 1; done' || { echo "To fix the format: just fmt" >&2; exit 1; }
    @{{ tools }} just _recipes
    @{{ tools }} actionlint .github/workflows/*
    @{{ tools }} lychee -q --offline --include-fragments README.md
    @echo "lint: ok"

# Find mistakes in the shell inside every recipe: shellcheck & shfmt don't look there. just's own {{ }} becomes a word
[private]
[script]
_recipes:
    dir=$(mktemp -d)
    just --dump --dump-format json > "$dir/all.json"
    cp .editorconfig "$dir"
    # The tests use what those above them made, so they are checked as they run: joined
    for suite in $(jq -r '.modules | keys[]' "$dir/all.json"); do just join-tests "$suite" > "$dir/$suite.test.sh"; done
    # shellcheck disable=SC2164 # a recipe stops when cd fails, which shellcheck cannot know
    cd "$dir"
    names=$(jq -er '.recipes[] | select(.body != []).name' all.json)
    for name in $names; do
        # A line is a list of text & of lists, which are what just puts in. Before a command, @ & - are just's too
        jq -er --arg name "$name" '.recipes[$name] | (if .shebang then "" else "^[@-]+" end) as $sigil
            | .body[] | map(strings // "just_value") | join("") | sub($sigil; "")' all.json > "$name.sh"
    done
    shellcheck -s bash -- *.sh
    # shellcheck disable=SC2046 # no name in here has a space
    shfmt -d -- *.test.sh $(jq -er '.recipes[] | select(.shebang and .body != []).name + ".sh"' all.json) # the other recipes have a whole command on a line

# Put every script, & the layout of the justfiles, in the one format. What `lint` says of the shell in a recipe is to change by hand
fmt: _tools
    @{{ tools }} bash -c 'shfmt -w . && for f in justfile tests/*.just; do just --fmt -f $f || exit 1; done'

# Run `just lint` before every commit, from now on
hooks:
    git config core.hooksPath .githooks

# --pull=never first: else each run asks the registries about images that are here already
_tools:
    @podman build -q --pull=never -t localhost/stowah-lint lint &> /dev/null || podman build -q -t localhost/stowah-lint lint > /dev/null

# Write the recipes of tests/SUITE.just as the one script that its container runs, as there is no just in there
[private]
[script]
join-tests suite:
    # shellcheck disable=SC2016 # what it prints is for the script, not expanded here
    just={{ quote(just_executable()) }} file=tests/{{ suite }}.just
    tests=$("$just" --summary --unsorted | grep -oP '\b{{ suite }}::\K\S+') || {
        echo "$file has no test" >&2
        exit 1
    }
    "$just" {{ suite }}::_helpers
    for test in $tests; do
        # A failed test names its line in that file: `off` is how many lines further on it is in this script
        line=$(grep -n "^$test:" "$file")
        printf '\noff=$((LINENO - %s))\n' "${line%%:*}"
        "$just" "{{ suite }}::$test"
    done
    printf '\necho "%s: $pass passed, $fail failed"\n[[ $fail == 0 ]]\n' {{ suite }}

# Fast tests, with every outside program faked. As you, not root (keep-id): some check what a user may do
[script]
test:
    tests=$({{ quote(just_executable()) }} join-tests unit)
    podman build -q -t localhost/stowah-test-system --target system tests > /dev/null
    podman run --rm -i --network=none --userns=keep-id --security-opt label=disable -v "$PWD:/src:ro" -w /src localhost/stowah-test-system \
        bash -c 'cat > /tmp/unit.sh && [[ -s /tmp/unit.sh ]] && exec bash /tmp/unit.sh < /dev/null' <<< "$tests"

# Real signatures, registry & systemd, in a throwaway container: needs sudo
[script]
test-system:
    tests=$({{ quote(just_executable()) }} join-tests system)
    podman=(podman)
    [[ $(id -u) == 0 ]] || podman=(sudo podman)
    for target in system registry; do
        "${podman[@]}" build -q -t "localhost/stowah-test-$target" --target "$target" tests > /dev/null
    done
    n=stowah-test-$$
    # shellcheck disable=SC2154 # c is set in the trap
    trap 'for c in "$n-reg" "$n"; do "${podman[@]}" rm -f -t 2 -v "$c" > /dev/null || true; done' EXIT
    "${podman[@]}" run -d --name "$n" --privileged --systemd=always -v /dev:/dev -v "$PWD/stowah:/usr/bin/stowah:ro" \
        -v /var/tmp -v /var/lib/extensions.mutable localhost/stowah-test-system > /dev/null
    "${podman[@]}" run -d --name "$n-reg" --network "container:$n" localhost/stowah-test-registry > /dev/null
    "${podman[@]}" exec "$n" systemctl is-system-running --wait > /dev/null || true
    "${podman[@]}" exec -i "$n" bash -c 'cat > /system.sh && [[ -s /system.sh ]] && exec bash /system.sh < /dev/null' <<< "$tests"

# Install to PREFIX
install prefix="/usr":
    install -Dm0755 stowah "{{ prefix }}/bin/stowah"
    install -Dm0644 -t "{{ prefix }}/lib/systemd/system" systemd/stowah.service systemd/stowah.timer

# Write a release's files: the script with its version set, & its units
release-assets tag dir:
    sed 's/^readonly VERSION=.*/readonly VERSION={{ trim_start_match(tag, "v") }}/' stowah > "{{ dir }}/stowah"
    grep -qx 'readonly VERSION={{ trim_start_match(tag, "v") }}' "{{ dir }}/stowah"
    cp systemd/stowah.service systemd/stowah.timer "{{ dir }}/"
