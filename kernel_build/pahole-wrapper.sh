#!/bin/sh
# Run the local pahole v1.31 build with the flags needed for 5.10 BTF.
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
LD_LIBRARY_PATH="$DIR/pahole-1.31/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
  exec "$DIR/pahole-1.31/pahole" \
    --skip_encoding_btf_enum64 \
    --skip_encoding_btf_decl_tag \
    --skip_encoding_btf_type_tag "$@"
