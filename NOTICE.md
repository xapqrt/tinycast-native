# Notice

Tinycast Native is an independent implementation, not a fork.

It was informed by reading https://github.com/abue-ammar/tinycast, which is
licensed under the GNU Affero General Public License v3.0. Specifically:

- the cause of the launch deadlock (`NSWorkspace.openApplication(at:configuration:)`
  with no completion handler, behind a serial LaunchServices queue) was identified
  from that project's launch code and its watchdog;
- the activation-policy technique (switch to `.regular` while a window is open,
  back to `.accessory` when it closes) follows the approach in
  `Tinycast/Platform/ActivationPolicy.swift`;
- the Carbon `RegisterEventHotKey` approach for a global hotkey is the same
  documented API, implemented separately here.

No source file from that project is copied or modified in this repository. If you
intend to redistribute this work together with Tinycast code, the AGPL's terms
apply to that combination; this repository alone is MIT (see `LICENSE`).
