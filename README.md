<p align="center"><img src="docs/images/icon.png" width="128" alt=""></p>
<h1 align="center">Halcyon</h1>
<p align="center">See what is wrong with your Wi-Fi, test a fix, and know whether it really helped. (currently only for MacOS)</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.jpg">
    <img src="docs/images/overview-light.jpg" width="820" alt="The Overview: a calm connection drawn as water, with a score of 99 and the delay to the router, provider and internet">
  </picture>
</p>

## Install

1. Open **Terminal** (press ⌘ Space, type `Terminal`, press Return).
2. Paste this line and press Return:

```bash
curl -fsSL https://raw.githubusercontent.com/IncognitoQuack/halcyon/main/install.sh | bash
```

That is all. Halcyon downloads, installs and opens by itself, with no password.
It needs macOS 14 or newer. Run the same line again to update.

<details>
<summary>Prefer to install by hand?</summary>

Download `Halcyon.zip` from [Releases](https://github.com/IncognitoQuack/halcyon/releases/latest), open it, and drag Halcyon to Applications.
The app is not notarized by Apple, so macOS blocks it the first time. Try to open it once, then go to
System Settings → Privacy & Security and click **Open Anyway**.
</details>

<details>
<summary>Uninstall</summary>

Quit Halcyon from its menu bar icon and drag it from Applications to the Bin. Your history is in
`~/Library/Application Support/Halcyon`; delete that folder too if you want it gone.
</details>

## What it does

- **Names the weak link.** Is it your Wi-Fi, your provider, or slow name lookups? The graph is the water: a steady connection looks calm because it is.
- **Proves things.** Old and new settings take turns, again and again. "No real difference" is allowed to win.
- **AirDrop on trial.** Tests whether AirDrop's radio is what makes your calls and games stutter.
- **DNS Lab.** Races 18 services. The fastest must beat yours again in a fresh final before you are told to switch, and the old setting returns by itself unless you keep the new one.
- **Speed under load.** Not just how fast, but whether the line stays usable while it is busy.
- **Channels, Room Map, Devices and Safety.** See your neighbours' networks, map the weak corners, find out who is connected and what is left open.

<p align="center"><img src="docs/images/channels.jpg" width="640" alt="The Channels page: nearby networks drawn by channel, width and signal"></p>

## Light on your system

Measured: about 0.5% of one core with the window open and 0.25% hidden. In eight on/off
rounds it made no measurable difference to ping. A speed test is the exception: it can use up to 480 MB on a fast line.

## Private

No account and no tracking; history stays on your Mac. Halcyon contacts Cloudflare and Google to time
the connection, Cloudflare for speed tests, the DNS services listed in DNS Lab when you run it, and Apple
to spot a sign-in page when the internet stops answering.

## Early version

This is 0.1. The DNS switch and the AirDrop test change system settings; their logic is tested, but they
have had little real-world use. Halcyon suggests router channels but cannot change them for you. Please
[report problems](https://github.com/IncognitoQuack/halcyon/issues).

## Build it yourself

With [Rust](https://rustup.rs) and Apple's Command Line Tools (`xcode-select --install`):

```bash
./build.sh && open build/Halcyon.app
```

Run the tests with `cd core && cargo test`. See [how it is built](docs/architecture.md) and
[how it compares](docs/research.md).

[MIT licence](LICENSE). Work by others is listed in [NOTICES](mac/Resources/NOTICES.txt).
