Recorded and synthetic command output for the uplink command layer (router/engine/uplink.uc),
used by rig/uplink_unit.uc.

hw-*  recorded on the TL-MR6400 v7 (OpenWrt r38717-22c74e201c, uqmi from that snapshot) on 4 Dec 2026,
      with read-only commands only (uqmi --get-*, ubus call network.interface dump, ip route).
      No SIM was inserted and no uplink was connected. Location identifiers (tracking area, eNodeB, cell id)
      and the ULA prefix are replaced with fake values. No IMEI/ICCID/IMSI or MAC is recorded.
syn-* synthetic: built by hand from the output code in uqmi's source (uqmi/commands-nas.c,
      git.openwrt.org/project/uqmi.git 7914da4) for states the router could not show (registered, 3G, 5G EN-DC,
      two default routes). Not recorded.
