#!/bin/bash
# wv-install-source.sh -- which install is running, and which clone it came
# from (wv-4aad72).
#
# Sourced by scripts/lib/wv-config.sh, and on its own by
# scripts/lib/wv-post-tool-use.sh, whose lint-only hook path never loads
# wv-config.sh. Reads only HOME, WV_LIB_DIR and WV_CONFIG_DIR. No side effects
# on source.

[ -n "${_WV_INSTALL_SOURCE_LOADED:-}" ] && return 0
_WV_INSTALL_SOURCE_LOADED=1

# wv_install_provenance_file — path to the INSTALL_PROVENANCE of the install
# actually running, or empty.
#
# Shared by wv --version and wv doctor so the two can never describe different
# installs. The resolution is not just "$WV_LIB_DIR/lib/...": honour WV_LIB_DIR
# for a RELOCATED install, but not when it points at the source checkout, where
# WV_LIB_DIR is scripts/ and reading provenance from there would describe the
# working tree rather than any installed copy.
wv_install_provenance_file() {
    local dir="${WV_LIB_DIR:-${HOME}/.local/lib/weave}"
    if [ -f "$dir/wv" ] || [ -f "$dir/../scripts/wv" ]; then
        dir="${HOME}/.local/lib/weave"
    fi
    [ -f "$dir/lib/INSTALL_PROVENANCE" ] || return 1
    printf '%s' "$dir/lib/INSTALL_PROVENANCE"
}

# wv_source_root — the clone the running install was built from, read from the
# source-path pointer install.sh writes. Every reader of the pointer goes
# through here (wv-4aad72).
#   0: prints the clone's physical path.
#   1: no usable pointer (none, empty, or naming no directory).
#   2: the pointer is stale. It names a clone, but INSTALL_PROVENANCE records
#      a different source for the running install, as when a release asset was
#      installed over an earlier clone install. Prints "<pointer>\t<installed
#      from>". Comparing against, or reinstalling from, that clone would judge
#      or replace the install with older code.
# An install whose provenance has no source_path cannot be checked and keeps
# the pointer's word.
wv_source_root() {
    local ptr="${WV_CONFIG_DIR:-$HOME/.config/weave}/source-path" src prov from
    [ -f "$ptr" ] || return 1
    src=$(cat "$ptr" 2>/dev/null) || return 1
    [ -n "$src" ] && [ -d "$src" ] || return 1
    src=$(cd "$src" && pwd -P) || return 1
    if prov=$(wv_install_provenance_file); then
        from=$(grep -m1 '^source_path=' "$prov" 2>/dev/null | cut -d= -f2-)
        if [ -n "$from" ] && [ "$from" != unknown ]; then
            [ -d "$from" ] && from=$(cd "$from" && pwd -P)
            if [ "$from" != "$src" ]; then
                printf '%s\t%s' "$src" "$from"
                return 2
            fi
        fi
    fi
    printf '%s' "$src"
}

