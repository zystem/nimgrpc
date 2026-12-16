#!/bin/sh
# The OSS-Fuzz "compile" step runs this file and nothing else (bash -eux $SRC/build.sh); the work
# is in build.py. Glue only, as the rule for shell scripts allows.
set -eu
exec python3 "${SRC:?SRC is not set}/build.py"
