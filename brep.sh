#!/usr/bin/env bash
set -Eeuo pipefail

BREP_DIR=/usr/src/brep
JOBS=$(nproc 2>/dev/null || echo 1)

die() { echo "brep: error: $*" >&2; exit 1; }
valid() { [[ "$1" =~ ^[a-zA-Z0-9._+-]+$ && "$1" != "." && "$1" != ".." ]]; }
log() { echo "brep: $*"; }

usage() {
    echo "Usage: brep --add URL [--name NAME] [--mkdir] | --remove NAME | -i NAME | -iq NAME"
}

name_from_url() {
    local n=${1%%[\?#]*}
    n=${n##*/}
    n=${n%.git}
    n=${n%.tar.gz}; n=${n%.tgz}; n=${n%.tar.xz}
    n=${n%.tar.bz2}; n=${n%.tar}; n=${n%.zip}
    echo "$n"
}

buildable() {
    [[ -f $1/INSTALL || -f $1/configure ||
       -f $1/CMakeLists.txt || -f $1/Makefile ||
       -f $1/makefile ]]
}

run() {
    if ((QUIET)); then
        "$@" >"$LOG" 2>&1 || { cat "$LOG" >&2; die "Command failed."; }
    else
        "$@" || die "Command failed."
    fi
}

add() {
    local url=$1 name=${2:-$(name_from_url "$1")}
    local tmp archive src

    valid "$name" || die "Invalid repository name."
    [[ ! -e $BREP_DIR/$name ]] || die "$name already exists."
    [[ $url =~ ^(https?://|git@|ssh://) ]] || die "Unsupported URL."

    tmp=$(mktemp -d "$BREP_DIR/.brep.XXXXXX")
    trap 'rm -rf -- "$tmp"' RETURN

    log "fetching $name"

    if [[ $url == *.git || $url == git@* || $url == ssh://* ]]; then
        command -v git >/dev/null || die "Git is required."
        git clone "$url" "$tmp/repo"
    else
        command -v curl >/dev/null || die "curl is required."
        archive=$tmp/archive
        src=$tmp/source
        mkdir "$src"
        curl -fLsS "$url" -o "$archive"

        case "$url" in
            *.tar.gz*|*.tgz*) tar -xzf "$archive" -C "$src" ;;
            *.tar.xz*)        tar -xJf "$archive" -C "$src" ;;
            *.tar.bz2*)       tar -xjf "$archive" -C "$src" ;;
            *.tar*)           tar -xf "$archive" -C "$src" ;;
            *.zip*)
                command -v unzip >/dev/null || die "unzip is required."
                unzip -q "$archive" -d "$src"
                ;;
            *) die "Unsupported archive format." ;;
        esac

        shopt -s dotglob nullglob
        local -a entries=("$src"/*)
        shopt -u dotglob nullglob

        if [[ ${#entries[@]} == 1 && -d ${entries[0]} ]]; then
            mv "${entries[0]}" "$tmp/repo"
        else
            mv "$src" "$tmp/repo"
        fi
    fi

    mv "$tmp/repo" "$BREP_DIR/$name"
    log "added $name"
}

remove() {
    local repo=$BREP_DIR/$1

    valid "$1" || die "Invalid repository name."
    [[ -d $repo ]] || die "Repository not found."

    log "uninstalling $1"

    if [[ -f $repo/Makefile || -f $repo/makefile ]]; then
        (cd "$repo" && make uninstall) ||
            die "Uninstall failed; source preserved."
    else
        log "no automatic uninstall target found"
    fi

    rm -rf -- "$repo"
    log "removed $1"
}

install() {
    local name=$1 repo=$BREP_DIR/$1 tmp src
    local -a cmd

    valid "$name" || die "Invalid repository name."
    [[ -d $repo ]] || die "Repository not found."

    tmp=$(mktemp -d)
    trap 'rm -rf -- "$tmp"' RETURN
    cp -a "$repo/." "$tmp/"

    if buildable "$tmp"; then
        src=$tmp
    elif buildable "$tmp/src"; then
        src=$tmp/src
    else
        die "No supported build system found."
    fi

    LOG=$tmp/build.log
    log "building $name with $JOBS jobs"

    if [[ -f $src/INSTALL ]]; then
        (cd "$src" && run sh ./INSTALL)

    elif [[ -f $src/configure ]]; then
        (
            cd "$src"
            run ./configure
            run make -j"$JOBS"
            run make install
        )

    elif [[ -f $src/CMakeLists.txt ]]; then
        command -v cmake >/dev/null || die "CMake is required."
        run cmake -S "$src" -B "$tmp/build"
        run cmake --build "$tmp/build" --parallel "$JOBS"
        run cmake --install "$tmp/build"

    else
        (
            cd "$src"
            cmd=(make)
            ((QUIET)) && cmd=(-s make)
            run "${cmd[@]}" -j"$JOBS"
            run "${cmd[@]}" install
        )
    fi

    log "$name successfully installed"
}

ACTION=
URL=
NAME=
MKDIR=0
QUIET=0

while (($#)); do
    case $1 in
        --add)    ACTION=add; URL=${2:?Missing URL}; shift 2 ;;
        --name)   NAME=${2:?Missing name}; shift 2 ;;
        --remove) ACTION=remove; NAME=${2:?Missing name}; shift 2 ;;
        -i)       ACTION=install; NAME=${2:?Missing name}; shift 2 ;;
        -iq)      ACTION=install; QUIET=1; NAME=${2:?Missing name}; shift 2 ;;
        --mkdir)  MKDIR=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
done

[[ -n $ACTION ]] || { usage; exit 1; }

if [[ ! -d $BREP_DIR ]]; then
    ((MKDIR)) || die "$BREP_DIR doesn't exist. Use --mkdir."
    mkdir -p "$BREP_DIR"
fi

case $ACTION in
    add)     add "$URL" "$NAME" ;;
    remove)  remove "$NAME" ;;
    install) install "$NAME" ;;
esac
