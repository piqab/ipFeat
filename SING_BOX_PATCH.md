# ipFeat sing-box patch

This document is the complete source and behavior checklist for porting the local macOS sing-box patch. The base is sing-box `v1.14.4` at commit `c005f35300ce76427dc285481ec5695f5b179cd2`. [Patch revision 10](patches/sing-box-1.14.4-ipfeat-10.patch) is applied by [build-patched-sing-box.sh](scripts/build-patched-sing-box.sh). VPS installations use an official sing-box binary.

## Why the local patch exists

1. Apply app, group and saved process rules without restarting TUN or dropping existing connections.
2. Attribute a connection to its socket owner and verified parent chain. This lets a child such as `curl`, `ssh` or `git` inherit the relevant app's route.
3. Before a new IPv4 connection, ask ipFeat for a route when an app's child command has no saved choice, including private IPv4 destinations.
4. Ask for a route for any unlisted app, command or background process on its first routed IPv4 connection. ipFeat always enables this policy option. A saved route applies to later launches; a one-time choice applies only to the current launch. Each choice carries a separate local-network permission.
5. Route direct local connections through a physical interface selected from the current macOS route table for each destination, falling back to the current physical default interface. A network change does not require rewriting a saved interface name or subnet.
6. Persist IPv4 upload and download counters by actual outbound, day and verified process ancestry while ipFeat's window is closed.

IPv4 configuration generation, profiles, groups, local network access, WebKit handling and the user interface live in ipFeat.

## Complete source inventory

The patch changes these 33 sing-box source files. When porting, review each change against the target release; a successful textual apply is insufficient.

| File | Required change |
| --- | --- |
| `adapter/platform.go` | Add process start time and verified ancestor executable paths to `ConnectionOwner`. |
| `box.go` | Register the traffic tracker when `IPFEAT_TRAFFIC_PATH` is set, without opening a network API. |
| `cmd/sing-box/cmd.go` | Register the `--ipfeat-policy` CLI flag. |
| `cmd/sing-box/cmd_check.go` | Validate the policy alongside the base config in `sing-box check`. |
| `cmd/sing-box/cmd_run.go` | Load policy before starting, then watch its SHA-256 for live updates. |
| `cmd/sing-box/cmd_version.go` | Print the exact `ipFeat patch: 1.14.4-10` marker. |
| `common/dialer/default.go` | Use the per-destination physical route control for ipFeat's local direct outbound instead of the default-interface binding. |
| `common/dialer/ipfeat_local_darwin.go` | Read current Darwin routes for each local connection, reject every TUN and loopback interface, and bind the most specific physical route. |
| `common/dialer/ipfeat_local_darwin_test.go` | Test longest-prefix selection, alternate TUN names and the physical default fallback. |
| `common/dialer/ipfeat_local_other.go` | Keep a non-Darwin build fallback. |
| `common/process/ancestor_darwin.go` | Read verified process identity and walk the Darwin parent chain. |
| `common/process/ancestor_darwin_test.go` | Test identity, UID, login bridge and ancestry. |
| `common/process/searcher_darwin_shared.go` | Verify socket owner identity before attributing the path; reject ambiguous UDP owners. |
| `common/trafficcontrol/ipfeat_stats.go` | Checkpoint byte deltas per IPv4 flow and day, persist atomic snapshots and restore them on engine restart. |
| `common/trafficcontrol/ipfeat_stats_test.go` | Test restart persistence, per-flow checkpointing and daily splits. |
| `common/trafficcontrol/manager.go` | Record final flow deltas and start the periodic statistics writer. |
| `option/outbound.go` | Carry an internal dynamic-local-route dialer option without adding a public JSON field. |
| `option/rule.go` | Accept `ancestor_process_path_regex` in route rules. |
| `option/rule_set.go` | Accept the same condition in headless rule sets. |
| `route/ipfeat_live.go` | Validate and atomically replace live rules, prompt metadata and known paths; invalidate removed saved decisions. |
| `protocol/direct/outbound.go` | Enable the dynamic route control only for the `ipfeat-local-direct` outbound. |
| `route/ipfeat_prompt.go` | Prompt for attributed IPv4 processes; ask for a one-flow decision when ownership cannot be verified; carry local permission and cache per-launch process decisions. |
| `route/ipfeat_prompt_test.go` | Test child, unknown and unattributed prompts, delayed replies and cache invalidation. |
| `route/process_cache.go` | Bypass stale Darwin process-owner cache while live policy is enabled. |
| `route/route.go` | Run non-final sniff actions before deciding whether to prompt; use the live rules for matching. |
| `route/router.go` | Hold atomic policy and synchronized prompt state; expose current rules. |
| `route/rule/rule_default.go` | Compile ancestor conditions in ordinary rules. |
| `route/rule/rule_headless.go` | Compile ancestor conditions in headless rules. |
| `route/rule/rule_item_process_path_regex.go` | Match regexes against the owner path or verified ancestor paths. |
| `route/rule/rule_item_process_path_regex_test.go` | Test owner and ancestor matching boundaries. |
| `route/rule/rule_set.go` | Classify ancestor conditions as process rules. |
| `route/rule/rule_set_local.go` | Synchronize reads and cleanup of local rule sets. |
| `route/rule_conds.go` | Classify ancestor conditions as process conditions. |

## Live policy

ipFeat writes `sing-box-base.json` and `sing-box-policy.json` under `~/Library/Application Support/ipFeat/`. The base contains TUN, DNS, inbounds, outbounds and stable rules. The policy contains rules that can change while sing-box runs:

```json
{
  "rules": [
    {"process_path_regex": ["^/Applications/Example\\.app/"], "action": "route", "outbound": "proxy"}
  ],
  "prompts": [
    {
      "application_id": "UUID",
      "application_name": "Example",
      "process_path_regex": ["^/Applications/Example\\.app/"],
      "exclude_process_paths": ["/usr/bin/ssh"]
    }
  ],
  "ask_unknown_processes": true,
  "known_process_paths": ["/usr/bin/ssh", "/opt/homebrew/bin/brew"],
  "known_process_path_regex": ["^/Applications/Example\\.app/"],
  "socket_path": "/Users/USER/Library/Application Support/ipFeat/child-route.sock"
}
```

The engine starts with `run --ipfeat-policy PATH`; validation uses `check -c BASE --ipfeat-policy POLICY`. ipFeat atomically replaces the policy file. sing-box checks its SHA-256 every 250 ms and applies changed content after validating it. Invalid content leaves the previous table active and is logged; the watcher retries when the file content changes again. An absent or invalid policy at engine startup prevents startup. Existing TCP and UDP flows keep their selected outbound. Changing base outbounds, TUN or DNS still requires a service restart.

The policy accepts at most 2 MiB, 4,096 route rules, 256 prompt definitions, 4,096 known paths and 4,096 known path regexes. Live route rules must be self-contained ordinary or logical rules; rule-set references are rejected. Every route outbound must already exist in the base configuration. The live rules precede the base rules. `known_process_paths` includes permanent routes saved from prompts; `known_process_path_regex` includes configured apps. Known patterns match the socket owner only: an unlisted helper must not become exempt merely because Finder, iTerm2, or another registered app is an ancestor. A child prompt's `exclude_process_paths` includes its saved child commands and permanent process routes.

Revision 9 removes the domain prompt exclusions. An unlisted process must receive a prompt even when its destination matches a global domain rule. The engine still evaluates non-final sniff actions before the prompt; the user's route choice then takes precedence for that process launch. Ordinary sing-box clients continue to use standard `domain` and `domain_suffix` route rules in exported client JSON.

`ancestor_process_path_regex` matches only verified parent executable paths. Ordinary `process_path_regex` matches the socket owner's executable. ipFeat combines these conditions to cover an app and its descendants.

## macOS process attribution

- Look up the TCP or UDP socket owner by source address and port. Ambiguous UDP ownership must never be assigned to an arbitrary PID.
- Verify PID, UID and process start time before and after reading the executable path. Do not reuse a stale owner cache while live policy is active.
- Walk at most 16 parent processes with the same identity checks. Stop if identity cannot be verified, a PID is reused, a parent starts after its child, or the chain crosses an unauthorized UID boundary.
- The iTerm2 chain may cross exactly one verified system `/usr/bin/login` process. `login` itself is not treated as the app. Do not inherit through `sudo` or another root process.
- When `proc_pidinfo(PROC_PIDTBSDINFO)` is unavailable for `login`, use `kern.proc.pid` with the same identity checks.

When attribution is uncertain, do not invent a process identity or parent. A TUN IPv4 flow receives an unattributed, one-flow prompt; without an explicit answer it is blocked. No permanent executable rule can be saved from that prompt. `ancestor_process_path_regex` is available in ordinary and headless rules, matches verified ancestor paths only, and never matches the socket owner's path. Live policy disables the long-lived process-owner cache on macOS, because source ports can be reused by another program.

## Route prompts

Process prompts require a verified socket owner and a routed IPv4 destination. The destination's subnet, interface, port and matching domain rule no longer suppress the prompt. A child process needs a verified ancestor matching an enabled app or saved process route with child prompts enabled. New app and saved process entries enable child prompts by default. A saved child choice suppresses the corresponding child prompt; a saved process route suppresses the unknown prompt for its own executable path. A child choice is keyed by parent entry ID and executable path and persists in ipFeat settings. The unknown-process prompt is evaluated after child prompts for every UID, including system daemons with UID 0 or 200, when the socket owner has a verified PID and start time. The sing-box process itself is excluded to prevent recursive prompts. Unattributed IPv4 traffic entering `ipfeat-tun` is never silently routed: it is prompted for this flow alone, then blocked unless the user explicitly chooses a route.

The always-enabled unknown-process prompt covers processes absent from known app and command paths. The panel includes a separate **Allow local networks directly** choice. When selected, private, loopback and link-local IPv4 use `ipfeat-local-direct`; other IPv4 uses the selected outbound. Without it, local IPv4 is blocked for this prompt choice and for the resulting saved process or child rule. **Save route** creates a permanent executable-path rule in ipFeat's saved-process group; it is included in encrypted backups and later launches do not prompt for that executable itself. **Use once** keeps the selected route and local permission only for the current process instance. The engine receives the route tag and permission in both cases, while ipFeat separately writes a saved choice into its configuration and live policy. A transient choice is keyed by UID, PID, process start time and executable path. The parent path is included in the request to help identify helpers such as `git` launched by `brew`; the socket owner remains the actual process named in the prompt. The cache holds at most 1,024 entries; completed unknown entries are evicted oldest-first if it fills. Removing a saved route can prompt again on the next eligible connection from the same running process. Ordinary policy updates preserve unrelated unknown choices.

The engine sends one JSON line over a local Unix socket with `id`, `kind` (`child`, `unknown` or `unattributed`), `application_id`, `application_name`, `command_path`, `destination` and optional `parent_path`. The unattributed kind has no verified command path and offers **Use once** only; its choice is removed after use so a reused socket tuple cannot inherit permission. The reply contains the same `id`, `allow_local_network`, and either an existing outbound tag, `reject`, or `use_default: true` for the ordinary policy. `reject` blocks nonlocal traffic and blocks local traffic unless local permission was granted. The engine checks that the socket is owned by a non-root user and that the peer UID matches the socket owner; unknown tags and malformed replies are rejected. At most 16 prompts are in flight. Each connection waits up to 20 seconds, then is blocked if no answer has arrived. The socket request remains open while the route panel remains open; a later answer applies to subsequent flows from that process or unattributed flow. An absent UI, invalid answer or a full prompt queue also blocks the eligible connection. Each prompt has its own panel without an automatic close timer, so waiting for an AI response in one panel does not hide another process's prompt. Concurrent connections sharing a key share one request.

ipFeat generates rules in this order: IPv6 rejection, updater rule, domain sniffing, app redirects, local allowances and explicit app restrictions, global domain routes, saved child command choice, saved process route, app/group route, then default route. The prompt is evaluated after non-final sniff actions and before the first ordinary final rule, including a matching global domain route. The relevant patch files are `route/ipfeat_prompt.go`, `route/ipfeat_live.go` and `route/route.go`.

The `ipfeat-local-direct` outbound has a private dialer control. On each IPv4 connection it reads the current Darwin route table, excludes every `utun`, `tun`, `tap` and loopback interface, then binds the outbound socket to the most specific remaining route. If no specific physical route exists, it uses sing-box's current physical default interface, provided it is not a virtual TUN. The saved policy contains no interface name or connected-subnet CIDR for app and group local access. A missing physical route still yields a network error; the permission does not create network reachability.

ipFeat owns the corresponding configuration and UI in `RoutingModels.swift`, `RoutingStore.swift`, `SingBoxConfiguration.swift`, `ChildRoutePromptServer.swift` and `RoutePromptPanel.swift`. The Go patch does not persist saved routes, know about group names or choose an AI model. ipFeat writes those choices into the live policy and stores them in its encrypted configuration backup. IPv6 rejection and the direct local IPv4 rules are also generated by ipFeat, not by the prompt code.

## Traffic accounting

The macOS supervisor sets `IPFEAT_TRAFFIC_PATH` only for the patched engine's `run` process. This activates sing-box's existing connection tracker without enabling an HTTP controller. The tracker records upload and download byte deltas from TCP and UDP flows with IPv4 destinations. It uses the outbound actually selected when the flow began, including domain overrides and saved process choices. DNS outbounds and IPv6 are excluded. A flow with no verified owner contributes to its route total but not to any program total.

Every two seconds, and on a clean shutdown, the tracker writes `traffic-stats.json` atomically in the user's ipFeat application support directory. The file retains a stable source ID across engine restarts and stores the local calendar day, outbound tag, ordered owner and verified ancestor executable paths, and byte counts. It does not store destination addresses, domains or packet contents. Each short-lived flow contributes its final delta on close; long-lived flows are checkpointed every two seconds. A crash can lose traffic since the last checkpoint. A damaged statistics file disables accounting and logs an error without stopping routing. The file is mode `0600` and owned by the application-support directory's user.

ipFeat maps each entry to the nearest registered program in the verified owner/ancestor path list. Route and program totals are separate views over the same byte counts. Reset buttons store independent per-day baselines in `traffic-history.json`; they do not rewrite the engine's counters. Encrypted backup version 4 contains those baselines plus each distinct statistics source. An archive restored on the same Mac skips the source ID already present in its live statistics file, avoiding duplicate totals. Traffic outside sing-box, including connections that bypass its TUN, cannot be counted.

## Porting and verification

1. Pin the exact upstream commit and review all 33 files above against the new APIs, process structures, traffic tracker and rule compiler. Recheck Darwin `proc_bsdinfo` layout, socket-owner lookup and physical route selection. A matching sing-box version number or a clean textual apply does not establish compatibility.
2. Port the policy CLI, startup validation, 250 ms watcher, atomic routing table swap, ancestor matcher, process attribution and prompt protocol together. Update the `ipFeat patch` marker in `cmd_version.go`; ipFeat uses this marker and the installed engine path to detect a compatible local patch.
3. Update `scripts/build-patched-sing-box.sh`, `scripts/build-app.sh`, `scripts/install-patched-engine.sh`, `EngineManager.swift` and `SingBoxSettingsView.swift` to the new revision. Rebuild the bundled binary, regenerate its SHA-256 file and sign the app. Preserve the official engine for rollback and keep automatic official updates disabled while the patched engine is active.
4. Run the Go tests for process identity, ambiguous UDP ownership, the login bridge, `sudo` boundary, ancestor rule compilation, live policy, private and public IPv4 prompts, delayed replies, saved route deletion, route-interface selection, traffic checkpoints and restart persistence. Run Swift generator, statistics and backup tests; validate both base and policy with the patched `sing-box check`.
5. On a live TUN, verify that editing and bulk moving app or group rules does not restart the engine or drop unrelated existing flows. Check `curl -4 https://api.ipify.org` from iTerm2, public and local SSH, a saved unlisted process across two launches, **Use once** across two launches, a deleted saved route in an already-running process, a prompt left open beyond 20 seconds, independent resets for a program and a route, statistics after closing ipFeat, statistics after engine restart, and rollback to the official engine.

Prompt interception requires the patched local engine and a running ipFeat. The per-app child prompt is enabled by default for newly added apps. The global unknown-process prompt is always enabled by ipFeat. Revision 8 removed the UID threshold; revision 9 added private IPv4 prompts and dynamic local egress; revision 10 prevents tunnel recursion and exposes unattributed IPv4 flows for one-time decisions. The separate PF kill switch covers every UID, with a dedicated group exemption for sing-box's own physical connections. Traffic that never enters `ipfeat-tun`, including loopback handled on `lo0`, cannot trigger a sing-box prompt. TUN DNS packets handled by sing-box's internal DNS hijack also require separate interception work if they must prompt independently.
