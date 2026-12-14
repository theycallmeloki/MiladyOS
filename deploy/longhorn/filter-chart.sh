#!/bin/sh
# Longhorn 1.11 renders the legacy class generator even with defaultClass=false.
# Remove only that ConfigMap, preserving every other Helm document verbatim.
set -eu
awk '
function emit() {
  if (config && legacy) { removed++ } else { printf "%s", doc }
  doc = ""; config = legacy = 0
}
/^---[[:space:]]*$/ { emit() }
/^kind: ConfigMap$/ { config = 1 }
/^  name: longhorn-storageclass$/ { legacy = 1 }
{ doc = doc $0 "\n" }
END {
  emit()
  if (removed != 1) {
    print "Unexpected Longhorn chart layout. Review storage class generation." > "/dev/stderr"
    exit 1
  }
}'
