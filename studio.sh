#!/bin/zsh
# Start RS4 Studio: rebuilds if the Swift file changed, opens the control page, and keeps the gimbal link.
#   ./studio.sh          this Mac only
#   ./studio.sh phone    also lets your phone (same Wi-Fi) control it, after entering the pairing code
cd "$(dirname "$0")"
if [[ ! -x rs4studio || rs4studio.swift -nt rs4studio ]]; then
  echo "Building RS4 Studio…"; swiftc -O rs4studio.swift -o rs4studio || exit 1
fi
(sleep 1.5; open "http://127.0.0.1:8766") &
if [[ "$1" == "phone" ]]; then exec ./rs4studio --lan; else exec ./rs4studio; fi
