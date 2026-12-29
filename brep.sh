#!/usr/bin/env bash

readonly BREP_DIR="${BREP_DIR:-/usr/src/brep}"
PREFIX="${PREFIX:-/usr/local}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 1)}"

readonly GITHUB_API="https://api.github.com/search/repositories"
readonly SF_URL="https://sourceforge.net/projects"

QUIET=0
ACTION=
NAME=
URL=
WORKDIR=

die() {
    echo "brep: $*" >&2
    exit 1
}

usage() {
    echo "brep [--add URL] [--name NAME] [-s|-si|-i|-iq NAME]"
    echo "     [--update NAME] [--remove NAME] [--list]"
    echo "     [--prefix PATH] [--jobs N] [--mkdir]"
}

valid() {
    [[ $1 =~ ^[a-zA-Z0-9._+-]+$ && $1 != . && $1 != .. ]]
}

cleanup() {
    [[ -z $WORKDIR ]] || rm -rf "$WORKDIR"
}

trap cleanup EXIT

tmp() {
    WORKDIR=$(mktemp -d)
}

fetch() {
    wget -q --show-progress "$1" -O "$2"
}

clone() {
    git clone "$1" "$2"
}

unpack() {
    local archive=$1 dest=$2

    mkdir -p "$dest"

    case "$archive" in
        *.zip)
            unzip -qo "$archive" -d "$dest"
            ;;
        *)
            tar xf "$archive" -C "$dest"
            ;;
    esac

    local -a files=("$dest"/* "$dest"/.[!.]*)

    if [[ ${#files[@]} == 1 && -d ${files[0]} ]]; then
        mv "${files[0]}" "$WORKDIR/repo"
    else
        mv "$dest" "$WORKDIR/repo"
    fi
}

add() {
    local name=${NAME:-${URL##*/}}

    name=${name%.git}
    name=${name%.tar.gz}
    name=${name%.tgz}
    name=${name%.zip}

    valid "$name" || die "bad name"
    [[ -e "$BREP_DIR/$name" ]] && die "already exists"

    tmp

    case "$URL" in
        *.git|git@*|ssh://*)
            clone "$URL" "$WORKDIR/repo"
            ;;
        *)
            fetch "$URL" "$WORKDIR/archive"
            unpack "$WORKDIR/archive" "$WORKDIR/source"
            ;;
    esac

    mv "$WORKDIR/repo" "$BREP_DIR/$name"
    echo "added $name"
}

search() {
    local query="$1"
    local results
    local -a repos
    local i=1 choice

    echo "searching for $query..."

    wget -qO- "$SF_URL/$query/" >/dev/null 2>&1 &&
        echo "[s] SourceForge: $query"

    results=$(wget -qO- \
        --header="Accept: application/vnd.github+json" \
        "$GITHUB_API?q=$query&sort=stars&per_page=5")

    mapfile -t repos < <(
        echo "$results" |
        grep -oE '"full_name": "[^"]+|"clone_url": "[^"]+' |
        sed 's/.*": "//' |
        paste -d '|' - - 
    )

    for repo in "${repos[@]}"; do
        echo "[$i] ${repo%%|*}"
        ((i++))
    done

    ((QUIET)) && return

    read -r -p "> " choice

    case "$choice" in
        s)
            install_sf "$query"
            ;;
        q)
            return
            ;;
        *)
            [[ $choice =~ ^[0-9]+$ ]] || die "bad selection"
            repo=${repos[$((choice-1))]}
            install_remote "${repo#*|}" "$query"
            ;;
    esac
}

install_sf() {
    local name=$1

    tmp
    fetch "$SF_URL/$name/files/latest/download" "$WORKDIR/source.tar"
    unpack "$WORKDIR/source.tar" "$WORKDIR/source"

    mv "$WORKDIR/repo" "$BREP_DIR/$name"
    install "$name"
}

install_remote() {
    local url=$1 name=$2

    tmp
    clone "$url" "$WORKDIR/repo"

    mv "$WORKDIR/repo" "$BREP_DIR/$name"
    install "$name"
}

install() {
    local name=$1
    local src="$BREP_DIR/$name"
    local build

    tmp
    cp -a "$src/." "$WORKDIR/src"

    src="$WORKDIR/src"
    build="$WORKDIR/build"

    echo "building $name"

    if [[ -f $src/INSTALL ]]; then
        (cd "$src" && sh INSTALL)

    elif [[ -f $src/configure ]]; then
        (
            cd "$src"
            ./configure --prefix="$PREFIX"
            make -j"$JOBS"
            make install
        )

    elif [[ -f $src/autogen.sh ]]; then
        (
            cd "$src"
            sh autogen.sh
            ./configure --prefix="$PREFIX"
            make -j"$JOBS"
            make install
        )

    elif [[ -f $src/CMakeLists.txt ]]; then
        cmake -S "$src" -B "$build" \
            -DCMAKE_INSTALL_PREFIX="$PREFIX"
        cmake --build "$build" -j "$JOBS"
        cmake --install "$build"

    elif [[ -f $src/meson.build ]]; then
        meson setup "$build" "$src" --prefix="$PREFIX"
        meson compile -C "$build" -j "$JOBS"
        meson install -C "$build"

    else
        (
            cd "$src"
            make -j"$JOBS"
            make PREFIX="$PREFIX" install
        )
    fi

    echo "installed $name"
}

update() {
    git -C "$BREP_DIR/$1" pull --ff-only
}

remove() {
    local src="$BREP_DIR/$1"

    if [[ -f $src/Makefile ]]; then
        (cd "$src" && make uninstall)
    fi

    rm -rf "$src"
    echo "removed $1"
}

list() {
    ls -1 "$BREP_DIR"
}

while (($#)); do
    case "$1" in
        --add)
            ACTION=add
            URL=$2
            shift 2
            ;;
        --name)
            NAME=$2
            shift 2
            ;;
        -s|--search)
            ACTION=search
            NAME=$2
            shift 2
            ;;
        -si)
            ACTION=search
            QUIET=0
            NAME=$2
            shift 2
            ;;
        -i)
            ACTION=install
            NAME=$2
            shift 2
            ;;
        -iq)
            ACTION=install
            QUIET=1
            NAME=$2
            shift 2
            ;;
        --update)
            ACTION=update
            NAME=$2
            shift 2
            ;;
        --remove)
            ACTION=remove
            NAME=$2
            shift 2
            ;;
        --list)
            ACTION=list
            shift
            ;;
        --prefix)
            PREFIX=$2
            shift 2
            ;;
        --jobs)
            JOBS=$2
            shift 2
            ;;
        --mkdir)
            mkdir -p "$BREP_DIR"
            shift
            ;;
        -h|--help)
            usage
            exit
            ;;
        *)
            die "unknown argument: $1"
            ;;
    esac
done

case "$ACTION" in
    add)     add ;;
    search)  search "$NAME" ;;
    install) install "$NAME" ;;
    update)  update "$NAME" ;;
    remove)  remove "$NAME" ;;
    list)    list ;;
    *)       usage ;;
esac
