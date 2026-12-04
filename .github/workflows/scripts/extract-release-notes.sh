#!/usr/bin/env bash
# shellcheck shell=bash
##
## USAGE: __PROG__ <version>
##
## "__PROG__" prints the release notes for a version from CHANGELOG.md.
##
## The notes are the body of the version's section, without its heading or
## surrounding blank lines. It fails if CHANGELOG.md has no such section, or
## the section is empty.
##
## Usage example(s):
##   ./__PROG__ 1.5.2
##   ./__PROG__ v1.5.2
##   ./__PROG__ refs/tags/v1.5.2
##
## Commands
## - ./__PROG__ <version>    prints the release notes for the given version.

set -e

function usage {
  grep '^##' "$0" | sed -e 's/^##//' -e "s/__PROG__/$me/" >&2
}

me=$(basename "$0")
ROOTDIR="$(cd -- "$(dirname -- "$0")/../../.." &> /dev/null && pwd)"

version="$1"
# Accept the tag, with or without the refs/tags prefix, as well as the bare
# version used in the CHANGELOG.md headings.
version="${version#refs/tags/}"
version="${version#v}"

if [ -z "${version}" ]; then
    usage
    echo "version not provided!" 1>&2
    exit 1
fi

changelog="${ROOTDIR}/CHANGELOG.md"

# A section starts at a "## [<version>]" heading, optionally followed by the
# release date, and runs until the next "## " heading.
notes="$(awk -v heading="## [${version}]" '
    index($0, "## ") == 1 {
        if (found) {
            exit
        }
        found = ($0 == heading || index($0, heading " ") == 1)
        next
    }
    found {
        # Hold blank lines back so that the ones at the start and end of the
        # section are dropped.
        if (NF == 0) {
            if (printed) {
                blanks++
            }
            next
        }
        for (; blanks > 0; blanks--) {
            print ""
        }
        print
        printed = 1
    }
' "${changelog}")"

if [ -z "${notes}" ]; then
    echo "no release notes for ${version} in ${changelog}!" 1>&2
    exit 1
fi

printf '%s\n' "${notes}"
