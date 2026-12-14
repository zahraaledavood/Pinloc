# Pinloc
<p align="center">
  <img width="526" height="635" alt="pinloc" src="https://github.com/user-attachments/assets/b339b8af-2b44-4880-a70b-25ddf56a45b4" />
</p>


A lightweight, pastel bento-style macOS menu bar utility built in pure SwiftUI that keeps your live public IP, city, country flag, ISP, and network latency one glance away.

## Why I Built Pinloc

Many websites, banking portals, work dashboards, and regional services are sensitive to IP and location changes. Forgetting that a VPN is active—or not noticing when a VPN disconnects—can trigger security flags, lockouts, or lost access to important accounts.

I created **Pinloc** so anyone can verify their active location and IP address directly from the macOS menu bar before visiting IP-sensitive sites, without opening a browser tab or terminal.

## Features

- **At-a-Glance Menu Bar Badge:** Displays your current country flag and city code (with a toggle between **Compact Bar** and **Full IP Bar**).
- **Home Network Baseline & VPN Detection:** Save your everyday home city with one click to easily see whether you are **At Home** or routed through an active VPN/proxy (**VPN: Active**).
- **One-Click Copy IP:** Copy your public IPv4/IPv6 address to the clipboard immediately.
- **ISP & Live TCP Ping:** Check your current Internet Service Provider and re-measure TCP latency (`ms`) on demand.
- **Resilient Network Refresh:** Automatically detects Wi-Fi and VPN transitions and checks multiple geolocation providers over fresh sessions so your location updates reliably after connecting or disconnecting a VPN.
- **Zero External Dependencies:** Written in native SwiftUI and compiled directly with macOS Command Line Tools—no heavy IDE or third-party packages required.

## Requirements

- **macOS 13.0 (Ventura)** or later
- **Apple Command Line Tools** (if not already installed, run `xcode-select --install` in Terminal)

## Build & Install

1. Clone or download this repository:
   ```bash
   git clone [https://github.com/zahraaledavood/PinLoc.git](https://github.com/zahraaledavood/PinLoc.git)
   cd PinLoc
   ```
2. Build and launch `Pinloc.app` into `/Applications`:
   ```bash
   chmod +x build.sh
   ./build.sh
   ```
3. *(Optional)* To launch Pinloc automatically whenever you log in, open **System Settings → General → Login Items & Extensions**, click **+** under *Open at Login*, and select **Pinloc**.

## Feedback & Contributions

This project is open to new ideas, UI improvements, feature suggestions, and bug fixes! If you have an opinion on how to make Pinloc cleaner, cuter, or more useful, feel free to open an **Issue** or submit a **Pull Request**.
