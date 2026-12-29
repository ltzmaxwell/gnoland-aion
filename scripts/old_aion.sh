# Sourced by the upgrade gates. Old aion.land commits predate Go-style public names,
# so they are built with the last aion compiler that accepts them.
OLD_AION_REV=fdb8f49ea36c126d78633d2e6200e34df6f7ca0a

# build_old_aion <aion checkout> <dir>: puts that compiler, its stdlib and packages/llm in <dir>
build_old_aion() {
    git -C "$1" cat-file -e "$OLD_AION_REV^{commit}" 2>/dev/null ||
        git -C "$1" fetch -q --no-tags --depth=1 origin "$OLD_AION_REV" || return 1
    mkdir -p "$2" && git -C "$1" archive "$OLD_AION_REV" src packages | tar -x -C "$2" || return 1
    mkdir -p "$2/bin" && (cd "$2/src" && go build -o ../bin/aionc .)
}
