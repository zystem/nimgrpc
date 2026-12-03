#!/bin/sh
# Does AddressSanitizer still report a stack-use-after-return after many calls?
# On GitHub's ubuntu-24.04-arm gcc's does not (2026-12-03, gcc 13 and 14): it reports one
# early in a run, none after 20,000 calls of a function with a local buffer, and every such
# call then takes microseconds. clang's does. Run by CI with the compiler of the
# AddressSanitizer job (CC, default gcc): a check that went quiet must not pass for one.
set -eu
cc=${CC:-gcc}
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT

cat > "$d/uar.c" <<'C'
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sanitizer/asan_interface.h>
#include <sanitizer/common_interface_defs.h>

static char *volatile kept;
__attribute__((noinline)) static void keep(char *p) { p[0] = 1; kept = p; }
__attribute__((noinline)) static void f(void) { char b[64]; keep(b); }

/* the verdict is the exit code: 0 only for a report of the kind looked for */
static void on_death(void) {
  const char *d = __asan_get_report_description();
  _exit(d && strcmp(d, "stack-use-after-return") == 0 ? 0 : 3);
}

int main(void) {
  __sanitizer_set_death_callback(on_death);
  for (int i = 0; i < 100000; i++) f();
  f();
  fprintf(stderr, "read %d from a function that had returned, no report\n",
          *(volatile char *)kept);
  return 1;
}
C
$cc -O1 -g -fsanitize=address -o "$d/uar" "$d/uar.c"

rc=0
timeout 120 "$d/uar" > "$d/out" 2>&1 || rc=$?
if [ "$rc" != 0 ]; then
  cat "$d/out"
  echo "check-uar: $cc: no stack-use-after-return report after 100,000 calls (exit $rc)" >&2
  exit 1
fi

# the check of the check: with the detection off the same program must not pass
rc=0
ASAN_OPTIONS="${ASAN_OPTIONS:-}:detect_stack_use_after_return=0" \
  timeout 120 "$d/uar" > "$d/out" 2>&1 || rc=$?
if [ "$rc" != 1 ]; then
  cat "$d/out"
  echo "check-uar: $cc: with the detection off the program ended with $rc, not 1" >&2
  exit 1
fi
echo "check-uar: $cc: stack-use-after-return is reported after 100,000 calls"
