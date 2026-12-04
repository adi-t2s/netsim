// The overview every MCP client gets in the initialize result (server instructions), and from get_overview.
// Plain text, written for an AI that has never seen netsim. Keep tool names in step with tools.ts
// (test/schema.test.mjs checks that every tool named here exists).

export const OVERVIEW = `netsim: a bad-internet simulator on a test router

WHAT IT IS
netsim runs on an OpenWrt router (TP-Link TL-MR6400, Wi-Fi + 4G). Devices under test (tills, tablets, phones)
join its Wi-Fi or LAN, and netsim makes their connection bad on purpose: slow, laggy, lossy, dropping, blocked,
broken DNS, Wi-Fi kicks, a power cut. Use it to check that an app copes with poor shop Wi-Fi or 4G: retries,
timeouts, offline mode, error messages, no lost or duplicated orders and payments.

RULE MODEL
- Every impairment is a rule with an id (r-7), a kind (conditions, outage, block, dns, dhcp, wifi, uplink, power)
  and a mode. get_status lists the active rules with time left and kernel counters (proof it is working).
- Target: all LAN devices by default; devices: [IP or MAC] for some (from list_devices; a MAC follows the device
  if its IP changes); conditions and outages also take dest (IP, CIDR or domain) to hit one destination only.
- duration_s (1-3600, required by these tools): the rule removes itself then. hold: true means NO deadline.
- label: free text shown in status and the event log (e.g. the test case name).
- Rules stack: several can be active at once (up to 64). remove_rule ends one; extend_rule changes its deadline.

WHAT YOU CAN SIMULATE (tool to use)
- Slow, laggy or lossy link: apply_preset (good_4g, poor_4g, 3g, 2g_edge, congested_wifi, satellite, lossy,
  brownout; list_presets shows values), set_conditions for custom bandwidth, latency, jitter, loss, corruption,
  duplication, reordering. save_preset / delete_preset keep your own presets.
- Drops and outages: start_outage. drop = nothing gets through; flap = down down_s / up up_s, repeating;
  random = random short drops; brownout = up but crawling; large_packets = packets over max_bytes vanish
  (path-MTU black hole: pings and small requests work, big downloads and uploads stall).
- One backend failing while the rest works: block_host with dest. blackhole = hangs until timeout; refuse =
  fails at once; down_s + up_s = on and off (blocked, reachable, blocked...); kill_established = open connections
  cut mid-request (repeat_every_s to keep cutting).
- DNS faults: break_dns (timeout, nxdomain, servfail, slow), for all names or some domains, for a share of
  lookups (fail_pct, sticky), block_doh so apps can't bypass it.
- Addresses: rotate_ips gives devices new IPs (like changing network); reserve_ip / remove_reservation pin one;
  get_dhcp shows the pool and leases.
- Wi-Fi: kick_wifi_client (one MAC or "all", once or repeating), set_wifi_txpower (weak signal), restart_wifi
  (everyone drops and rejoins), get_wifi (clients and radios).
- Uplink and modem: get_uplink, switch_uplink (use wan, cellular or auto; kill one to force failover),
  modem_action (modem_restart, force 4g or 3g), restore_uplink.
- Turn the router off: turn_off_router (no internet, no LAN, no DHCP/DNS for duration_s, then a boot of boot_s);
  turn_on_router ends it early.
- Scenarios (timed sequences): list_scenarios, get_scenario, run_scenario, stop_scenario, save_scenario,
  delete_scenario. Built-in: degrade_recover, drop_30s_mid_session, flaky_evening, backend_down (params.dest),
  and the auto_* ones: auto_cafe (busy cafe Wi-Fi), auto_commute (4G on the move, tunnel, new IP), auto_power
  (power cut and recovery), auto_dns (DNS trouble), auto_chaos (everything, 10 min).
- What a device talks to: recent_lookups (names each device looked up lately, most data first); clear_lookups
  first to see only what one app screen does. Devices using their own encrypted DNS (DoH/DoT) don't show.
- Timeline: get_event_log (UTC, milliseconds; every change, phase switch, step and auto-revert, with source).
- Devices: list_devices, name_device / forget_device_name (readable names in status and the log).
- Clean up: reset_network removes everything, within 2 s.

SAFETY FACTS
- Every impairment reverts by itself at its deadline. Pick duration_s deliberately: the test length plus a margin.
- Never send hold: true unless the user explicitly asked for an indefinite impairment; a held rule stays until
  remove_rule or reset_network.
- The device that sends a request is never cut off from netsim's API (S1): outages, blocks and power-off spare
  it. Requests that would cut it (kicking itself, restarting Wi-Fi from Wi-Fi) answer 409 would_cut_requester and
  change nothing: send them from a wired device.
- reset_network is always safe, idempotent and fast. Call it at the end of every test, and whenever unsure.
- Wi-Fi, uplink, modem and parts of power-off are hardware-pending: on a test rig without that hardware they
  answer 409 (wifi_unavailable, uplink_unavailable) or say the tool is not available. That is expected; say so.
- netsim only affects the router's LAN devices. A reboot of the router always leaves a clean network.

RECOMMENDED WORKFLOW
1. get_status (is anything active?) and list_devices (find the device under test; use its MAC).
2. Apply one impairment with a target, a deliberate duration_s and a label naming the test.
3. Let the user (or a test) exercise the app; get_status shows the rule's counters and time left.
4. get_event_log to line up netsim's changes with the app's own logs (both in UTC).
5. reset_network at the end. Report what was applied, to which device, for how long.

WORKED EXAMPLES
A. "Does checkout survive poor 4G?"
   list_devices -> till MAC aa:bb:cc:dd:ee:ff. apply_preset {preset: "poor_4g", devices: ["aa:bb:cc:dd:ee:ff"],
   duration_s: 600, label: "checkout on poor 4G"}. Test, then reset_network.
B. "Find what the app talks to, then make one backend come and go."
   clear_lookups. Ask the user to open the app's order screen. recent_lookups {device: "aa:bb:cc:dd:ee:ff"} ->
   api.shop.example (most data), cdn.example. block_host {dest: "api.shop.example", mode: "refuse", down_s: 10, up_s: 30,
   devices: ["aa:bb:cc:dd:ee:ff"], duration_s: 600, label: "API on and off"}. The app should retry and recover each
   time; get_event_log shows each outage.phase switch.
C. "Big uploads hang but everything else works."
   start_outage {mode: "large_packets", max_bytes: 1200, devices: [...], duration_s: 300}. Small API calls work;
   photo or receipt uploads stall until the app's timeout.
D. "A whole bad afternoon in the cafe."
   run_scenario {name: "auto_cafe", devices: [...]} (5 min; router-wide steps such as Wi-Fi kicks apply to everyone).
   get_status shows the current step; stop_scenario ends it early and resets the network.
`;
