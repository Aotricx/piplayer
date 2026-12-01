#!/usr/bin/env bash
# NetworkManager keyfile escaping helpers (sourced by chroot-base.sh and verify-inside.sh).
# SSID: always written as the unambiguous byte-list form  ssid=72;101;108;108;111;
#   (a plain `ssid=a;b` string would be misparsed as a list because ';' is the list separator).
nm_ssid_bytes() { # stdin: raw SSID bytes -> "72;101;..."
  od -An -v -tu1 | tr -s ' \n' '\n\n' | grep . | sed 's/$/;/' | tr -d '\n'
}
# String values (psk): GKeyFile escaping. \ -> \\, leading/trailing space -> \s (else stripped).
nm_escape_str() { # stdin: raw value -> escaped, no newline
  LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/^ /\\s/' -e 's/ $/\\s/' | tr -d '\n'
}
