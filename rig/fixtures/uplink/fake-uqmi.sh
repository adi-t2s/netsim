#!/bin/sh
# Test double for uqmi on the Docker rig, which has no modem. Used only by rig/test_uplink.py to test the rule
# lifecycle (deadline, reset, watchdog, restart) of the modem actions; it proves nothing about a real modem.
# It logs its arguments to /tmp/fake-uqmi/calls.log and answers the read-only queries with the output
# recorded on the TL-MR6400 v7 (hw-*.txt). If /tmp/fake-uqmi/fail exists it fails like a missing device.
F=/tmp/fake-uqmi
echo "$*" >> "$F/calls.log"
if [ -e "$F/fail" ]; then cat "$F/hw-no-device.txt"; exit 2; fi
for a in "$@"; do
	case "$a" in
		--get-capabilities) cat "$F/hw-capabilities.txt"; exit 0 ;;
		--get-device-operating-mode) cat "$F/hw-operating-mode.txt"; exit 0 ;;
		--get-serving-system) cat "$F/hw-serving-system-searching.txt"; exit 0 ;;
		--get-system-info) cat "$F/hw-system-info-limited.txt"; exit 0 ;;
		--get-signal-info) cat "$F/hw-signal-lte.txt"; exit 0 ;;
		--uim-get-sim-state) cat "$F/hw-uim-sim-state.txt"; exit 0 ;;
		--set-*) exit 0 ;;
	esac
done
exit 0
