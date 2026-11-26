#!/usr/bin/env bash
# Shared reader for dispatcher/scout run and scan records. Source it; do not run it.
#
# record_index <dir> <key>...
#   Prints one line per <dir>/*.md (glob order): the file path, then the value of
#   each <key>, separated by \037 (unit separator). Read with:
#     while IFS=$'\037' read -r f k1 k2 ...; do ...; done
#   A value follows the `field` rule used across these scripts: the first line
#   starting with "<key>:", leading whitespace stripped; missing key -> empty.
#
# One awk process for all records instead of a `sed | head` pair per field per
# record: record dirs are never pruned, and per-field forks cost seconds.

record_index() {
  local dir="$1"
  shift
  local files=("$dir"/*.md)
  [ -e "${files[0]}" ] || return 0
  # POSIX awk only (the system awk may be mawk): no ENDFILE, so empty files are
  # detected by walking ARGV alongside FILENAME.
  awk -v OFS=$'\037' -v keys="$*" '
    BEGIN { nk = split(keys, k, " "); for (i = 1; i <= nk; i++) want[k[i]] = 1; next_arg = 1 }
    function emit(name,    i, line) {
      line = name
      for (i = 1; i <= nk; i++) line = line OFS ((k[i] in v) ? v[k[i]] : "")
      print line
    }
    # Records with no lines never trigger FNR == 1; emit them with empty values.
    function catch_up(upto) {
      split("", v)
      while (next_arg < ARGC && ARGV[next_arg] != upto) emit(ARGV[next_arg++])
    }
    FNR == 1 {
      if (file != "") emit(file)
      catch_up(FILENAME)
      next_arg++
      file = FILENAME
      split("", v)
    }
    {
      p = index($0, ":")
      if (p > 1) {
        key = substr($0, 1, p - 1)
        if ((key in want) && !(key in v)) {
          val = substr($0, p + 1)
          sub(/^[[:space:]]+/, "", val)
          v[key] = val
        }
      }
    }
    END {
      if (file != "") emit(file)
      catch_up("")
    }
  ' "${files[@]}"
}
