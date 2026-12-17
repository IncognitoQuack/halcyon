# What already exists, and where Halcyon stands

Checked 17 December 2026. "Read" means the source code was read. "Listed" means only public pages or
search results were seen, and the tool was not installed or run. Nobody has run these tools side by
side with Halcyon yet, so nothing below claims a measured win over a commercial product.

## The tools

| Tool | Seen | What it does well | What it does not do |
|---|---|---|---|
| [WiFi Explorer Pro 3](https://www.intuitibits.com/products/wifiexplorerpro3/) (US$149.99 listed) | Listed | Deep scan detail, passive capture, remote sensors, export, 2.4/5/6 GHz | A professional's analyser. Its page describes no testing of a change |
| [NetSpot](https://apps.apple.com/us/app/netspot-wifi-analyzer/id514951692?mt=12) (Pro about US$289 listed) | Listed | Floor-plan survey, coverage planning | Surveys are a paid feature according to [a rival's comparison](https://wifiheatmap.app/vs/netspot) |
| [Waveform bufferbloat test](https://www.waveform.com/tools/bufferbloat) | Listed | The well-known A+ to F grade for delay under load | Runs in a browser, so it cannot place the delay in the Wi-Fi or past it |
| Apple `networkQuality` | Run here | Capacity and responsiveness, built in | Command line only, no cause, no history |
| [NetPilot](https://github.com/humblemuzzu/netpilot) (MIT) | Read | Closest in spirit: health, stutter reasons, AirDrop radio fix | Applies the AirDrop fix without testing that it helps this Mac |
| [mac-wifi-guard](https://github.com/egebese/mac-wifi-guard) (MIT) | Read | Keeps the AirDrop radio down reliably | Same: no before/after proof |
| WiFi Lens (Apache-2.0) | Read | Clear spectrum view | Shows, does not decide |
| wifi-heatmapper (MIT) | Read | Heatmaps from real throughput tests | No stated error for the blanks it fills |
| dns-benchmark-tool (MIT) | Read | Many resolvers, good statistics | Picks the winner from the same samples that ranked it |
| Network Optimizer (source-available, not copied) | Read | Best channel reasoning of the group | Needs UniFi equipment |

## Matched

1. Live signal, noise, channel, width, rate and security, equal to macOS's own report when compared.
2. Nearby networks drawn by channel, width and signal.
3. Speed, plus delay under load, graded on the familiar A+ to F thresholds.
4. Resolver race, device list with makers, outage alerts, menu bar summary, history.

## Better, with the evidence

| Claim | Evidence | Limit |
|---|---|---|
| Rarely recommends a pointless DNS switch | In simulation, pointless switches: 94.1% with "pick the fastest", 1.2% with Halcyon. Worthwhile ones found: 100% and 81.9% | Simulated resolvers. The price of caution is missing about one real gain in five |
| Room map has less error and states it | In 60 simulated homes, error 1.79 dB against 2.52 dB for distance weighting; better in 59 | Simulated homes, not a surveyed one |
| Does not blame Wi-Fi because a router ignores pings | Found on a real home router: 3 of 11 pings to the router unanswered, none lost to the internet. Now a regression test | One router |
| Delay under load is measured only while the line is full | Its first version was wrong on a 440 Mbps line; only pings sent while the line is busy count now | One line |

## Original, as far as the tools read here show

1. **Proof Mode.** Any change is tested by switching back and forth, and reported as an interval with
   "no real difference" and "not sure" as ordinary answers.
2. **AirDrop on trial.** The radio is switched off and on in alternating blocks, and each block is
   labelled by what the interface really did.
3. **A fresh final.** The fastest resolver must win again on new measurements before it is recommended.
4. **A dead-man's switch for DNS.** The old setting returns by itself unless the change is confirmed,
   even if Halcyon crashes.
5. **Living water.** The graph is the picture: a steady line looks like calm water because it is one.

## What Halcyon does not beat

- **Ekahau and similar kits** use spectrum hardware. A Mac cannot see microwaves or channel occupancy.
- **WiFi Explorer Pro 3** shows far more about each access point, and can capture packets.
- **Mesh systems** change router channels by themselves. Halcyon has no router driver yet.
