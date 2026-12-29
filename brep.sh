#!/usr/bin/env bash
set -Eeuo pipefail

BREP_DIR="${BREP_DIR:-/usr/src/brep}"
PREFIX="${PREFIX:-/usr/local}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 1)}"

QUIET=0
WORKDIR=""

die() {
    echo "brep: error: $*" >&2
    exit 1
}

log() {
    echo "brep: $*"
}

cleanup() {
    [[ -z "$WORKDIR" ]] || rm -rf -- "$WORKDIR"
}

trap cleanup EXIT

valid() {
    [[ "$1" =~ ^[a-zA-Z0-9._+-]+$ &&
       "$1" != "." && "$1" != ".." ]]
}

usage() {
    cat <<'EOF'
Usage:
  brep --add URL [--name NAME] [--mkdir]
  brep --search PACKAGE
  brep -s PACKAGE
  brep -si PACKAGE
  brep -i PACKAGE
  brep -iq PACKAGE
  brep --update PACKAGE
  brep --remove PACKAGE
  brep --list

Options:
  --add URL       Add source repository
  --name NAME     Set repository name
  --search NAME   Search upstream providers
  -s NAME         Search upstream providers
  -si NAME        Search and interactively install
  -i NAME         Build and install source
  -iq NAME        Quiet build and install
  --update NAME   Update Git source
  --remove NAME   Uninstall and remove source
  --list          List available local packages
  --prefix PATH   Installation prefix
  --jobs NUMBER   Parallel compilation jobs
  --mkdir         Create BREP directory
  -h, --help      Show this help column
EOF
}

name_from_url() {
    local n=${1%%[\?#]*}

    n=${n##*/}
    n=${n%.git}
    n=${n%.tar.gz}
    n=${n%.tgz}
    n=${n%.tar.xz}
    n=${n%.tar.bz2}
    n=${n%.tar}
    n=${n%.zip}

    echo "$n"
}

buildable() {
    [[ -f $1/INSTALL ||
       -f $1/configure ||
       -f $1/CMakeLists.txt ||
       -f $1/meson.build ||
       -f $1/Makefile ||
       -f $1/makefile ]]
}

run() {
    if ((QUIET)); then
        "$@" >>"$LOG" 2>&1 ||
            {
                cat "$LOG" >&2
                die "Command failed: $*"
            }
    else
        "$@" || die "Command failed: $*"
    fi
}

prepare_workdir() {
    WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/brep.XXXXXX")
}

extract_archive() {
    local archive=$1 dest=$2

    mkdir -p "$dest"

    if unzip -tq "$archive" >/dev/null 2>&1; then
        command -v unzip >/dev/null ||
            die "unzip is required."
        unzip -q "$archive" -d "$dest"

    elif tar -tf "$archive" >/dev/null 2>&1; then
        tar -xf "$archive" -C "$dest"

    else
        die "Downloaded file is not a supported source archive."
    fi

    shopt -s dotglob nullglob
    local -a entries=("$dest"/*)
    shopt -u dotglob nullglob

    if (( ${#entries[@]} == 1 )) &&
       [[ -d ${entries[0]} ]]; then
        mv "${entries[0]}" "$WORKDIR/repo"
    else
        mv "$dest" "$WORKDIR/repo"
    fi
}

fetch_url() {
    local url=$1 destination=$2

    command -v wget >/dev/null ||
        die "wget is required."

    wget -q --show-progress \
        --content-disposition \
        "$url" -O "$destination" ||
        die "Source download failed."
}

fetch_git() {
    local url=$1 destination=$2

    command -v git >/dev/null ||
        die "Git is required."

    git clone "$url" "$destination" ||
        die "Git clone failed."
}

add() {
    local url=$1
    local name=${2:-$(name_from_url "$1")}
    local archive

    valid "$name" || die "Invalid repository name."
    [[ ! -e "$BREP_DIR/$name" ]] ||
        die "$name already exists."

    [[ "$url" =~ ^(https?://|git@|ssh://) ]] ||
        die "Unsupported URL."

    prepare_workdir

    log "fetching $name"

    if [[ "$url" == *.git ||
          "$url" == git@* ||
          "$url" == ssh://* ]]; then

        fetch_git "$url" "$WORKDIR/repo"

    else
        archive="$WORKDIR/archive"

        fetch_url "$url" "$archive"

        extract_archive "$archive" "$WORKDIR/source"
    fi

    mv "$WORKDIR/repo" "$BREP_DIR/$name"

    log "added $name"
}

search_github() {
    local package=$1
    local encoded results

    command -v wget >/dev/null ||
        die "wget is required."

    command -v python3 >/dev/null ||
        die "python3 is required for repository discovery."

    encoded=$(python3 -c \
        'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))' \
        "$package")

    log "searching GitHub..."

    results=$(wget -qO- \
        --header="Accept: application/vnd.github+json" \
        --user-agent="BREP-package-manager" \
        "https://api.github.com/search/repositories?q=${encoded}&sort=stars&per_page=5") ||
        {
            log "GitHub search unavailable."
            return 0
        }

    python3 -c '
import json,sys
try:
    data=json.load(sys.stdin)
    for item in data.get("items", []):
        print(item["full_name"] + "\t" +
              item["clone_url"] + "\t" +
              item.get("description", "").replace("\t", " "))
except Exception:
    pass
' <<< "$results"
}

search_sourceforge() {
    local package=$1
    local url="https://sourceforge.net/projects/$package/"

    command -v wget >/dev/null ||
        die "wget is required."

    log "checking SourceForge..."

    if wget --spider -q \
        --max-redirect=5 "$url"; then
        return 0
    fi

    return 1
}

search() {
    local package=$1
    local choice
    local sf_found=0
    local -a github_results=()

    valid "$package" ||
        die "Invalid package name."

    echo
    log "searching for $package"
    echo

    if search_sourceforge "$package"; then
        sf_found=1
        echo "[SF] SourceForge project: $package"
    else
        echo "[SF] No matching SourceForge project found."
    fi

    mapfile -t github_results < <(
        search_github "$package"
    )

    echo
    echo "GitHub repositories:"

    if ((${#github_results[@]})); then
        local i=1
        local entry

        for entry in "${github_results[@]}"; do
            printf " [%d] %s\n" "$i" "${entry%%$'\t'*}"
            ((i+=1))
        done
    else
        echo " No repositories found."
    fi

    echo

    if ((!sf_found)) && ((${#github_results[@]} == 0)); then
        log "No source packages found."
        return 1
    fi

    echo "Available sources:"
    ((sf_found)) && echo " [s] SourceForge"
    ((${#github_results[@]})) && echo " [1-${#github_results[@]}] GitHub"
    echo " [q] Cancel"

    read -r -p "Select source: " choice

    case "$choice" in
        s|S)
            ((sf_found)) ||
                die "SourceForge package unavailable."

            install_sourceforge "$package"
            ;;

        q|Q)
            log "cancelled"
            ;;

        *)
            if [[ "$choice" =~ ^[0-9]+$ ]] &&
               ((choice >= 1 && choice <= ${#github_results[@]})); then

                local selected="${github_results[$((choice-1))]}"
                local git_url="${selected#*$'\t'}"
                git_url="${git_url%%$'\t'*}"

                install_remote "$git_url" "$package"
            else
                die "Invalid selection."
            fi
            ;;
    esac
}

install_sourceforge() {
    local package=$1
    local url="https://sourceforge.net/projects/$package/files/latest/download"
    local archive

    echo
    echo "SourceForge package: $package"
    echo "Source: $url"
    echo
    read -r -p "Download and compile this source? [y/N] " answer

    [[ "$answer" =~ ^[Yy]$ ]] ||
        {
            log "cancelled"
            return 0
        }

    [[ ! -e "$BREP_DIR/$package" ]] ||
        die "Package already exists."

    prepare_workdir

    archive="$WORKDIR/archive"

    log "downloading SourceForge source..."

    fetch_url "$url" "$archive"

    extract_archive "$archive" "$WORKDIR/source"

    mv "$WORKDIR/repo" "$BREP_DIR/$package"

    log "source downloaded"

    install "$package"
}

install_remote() {
    local url=$1
    local package=$2

    valid "$package" || die "Invalid package name."

    echo
    echo "Git source: $url"
    echo

    read -r -p "Clone and compile this source? [y/N] " answer

    [[ "$answer" =~ ^[Yy]$ ]] ||
        {
            log "cancelled"
            return 0
        }

    [[ ! -e "$BREP_DIR/$package" ]] ||
        die "Package already exists."

    prepare_workdir

    fetch_git "$url" "$WORKDIR/repo"

    mv "$WORKDIR/repo" "$BREP_DIR/$package"

    log "source downloaded"

    install "$package"
}

install() {
    local name=$1
    local repo="$BREP_DIR/$1"
    local src
    local build="$WORKDIR/build"
    local -a cmd

    valid "$name" || die "Invalid package name."
    [[ -d "$repo" ]] || die "Repository not found."

    prepare_workdir

    cp -a "$repo/." "$WORKDIR/"

    if buildable "$WORKDIR"; then
        src="$WORKDIR"
    elif buildable "$WORKDIR/src"; then
        src="$WORKDIR/src"
    else
        die "No supported build system found."
    fi

    LOG="$WORKDIR/build.log"

    log "building $name"
    log "prefix: $PREFIX"
    log "jobs: $JOBS"

    if [[ -f "$src/INSTALL" ]]; then

        (
            cd "$src"
            run sh ./INSTALL
        )

    elif [[ -f "$src/autogen.sh" &&
            ! -f "$src/configure" ]]; then

        (
            cd "$src"
            run sh ./autogen.sh
            [[ -f configure ]] ||
                die "Autotools bootstrap failed."
            run ./configure --prefix="$PREFIX"
            run make -j"$JOBS"
            run make install
        )

    elif [[ -f "$src/configure" ]]; then

        (
            cd "$src"
            run ./configure --prefix="$PREFIX"
            run make -j"$JOBS"
            run make install
        )

    elif [[ -f "$src/CMakeLists.txt" ]]; then

        command -v cmake >/dev/null ||
            die "CMake is required."

        run cmake -S "$src" -B "$build" \
            -DCMAKE_INSTALL_PREFIX="$PREFIX"

        run cmake --build "$build" --parallel "$JOBS"
        run cmake --install "$build"

    elif [[ -f "$src/meson.build" ]]; then

        command -v meson >/dev/null ||
            die "Meson is required."

        run meson setup "$build" "$src" \
            --prefix="$PREFIX"

        run meson compile -C "$build" -j "$JOBS"
        run meson install -C "$build"

    else

        (
            cd "$src"

            cmd=(make)

            ((QUIET)) && cmd=(make -s)

            run "${cmd[@]}" -j"$JOBS"
            run "${cmd[@]}" PREFIX="$PREFIX" install
        )

    fi

    log "$name successfully installed"
}

update() {
    local repo="$BREP_DIR/$1"

    valid "$1" || die "Invalid package name."
    [[ -d "$repo" ]] || die "Repository not found."
    [[ -d "$repo/.git" ]] ||
        die "This package is not a Git repository."

    command -v git >/dev/null ||
        die "Git is required."

    log "updating $1"

    git -C "$repo" pull --ff-only ||
        die "Update failed."

    log "$1 updated"
}

remove() {
    local repo="$BREP_DIR/$1"

    valid "$1" || die "Invalid package name."
    [[ -d "$repo" ]] || die "Repository not found."

    log "uninstalling $1"

    if [[ -f "$repo/Makefile" ||
          -f "$repo/makefile" ]]; then

        (
            cd "$repo"
            make uninstall
        ) || die "Uninstall failed; source preserved."

    else
        log "no automatic uninstall target found"
    fi

    rm -rf -- "$repo"

    log "removed $1"
}

list() {
    echo "Installed source repositories:"
    echo

    local found=0
    local repo

    for repo in "$BREP_DIR"/*; do
        [[ -d "$repo" ]] || continue

        echo " - ${repo##*/}"
        found=1
    done

    ((found)) || echo "No repositories found."
}

ACTION=
URL=
NAME=
MKDIR=0

while (($#)); do
    case "$1" in

        --add)
            ACTION=add
            URL=${2:?Missing URL}
            shift 2
            ;;

        --name)
            NAME=${2:?Missing name}
            shift 2
            ;;

        --remove)
            ACTION=remove
            NAME=${2:?Missing name}
            shift 2
            ;;

        --search|-s)
            ACTION=search
            NAME=${2:?Missing package name}
            shift 2
            ;;

        -si)
            ACTION=search
            NAME=${2:?Missing package name}
            shift 2
            ;;

        -i)
            ACTION=install
            NAME=${2:?Missing package name}
            shift 2
            ;;

        -iq)
            ACTION=install
            QUIET=1
            NAME=${2:?Missing package name}
            shift 2
            ;;

        --update)
            ACTION=update
            NAME=${2:?Missing package name}
            shift 2
            ;;

        --list)
            ACTION=list
            shift
            ;;

        --prefix)
            PREFIX=${2:?Missing prefix}
            shift 2
            ;;

        --jobs)
            JOBS=${2:?Missing job count}
            [[ "$JOBS" =~ ^[1-9][0-9]*$ ]] ||
                die "Invalid job count."
            shift 2
            ;;

        --mkdir)
            MKDIR=1
            shift
            ;;

        -h|--help)
            usage
            exit 0
            ;;

        *)
            die "Unknown argument: $1"
            ;;
    esac
done

[[ -n "$ACTION" ]] ||
    {
        usage
        exit 1
    }

if [[ ! -d "$BREP_DIR" ]]; then
    ((MKDIR)) ||
        die "$BREP_DIR doesn't exist. Use --mkdir."

    mkdir -p "$BREP_DIR"
fi

case "$ACTION" in
    add)     add "$URL" "$NAME" ;;
    remove)  remove "$NAME" ;;
    install) install "$NAME" ;;
    search)  search "$NAME" ;;
    update)  update "$NAME" ;;
    list)    list ;;
esac
