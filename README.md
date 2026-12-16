# SimulatorWatch

A small macOS menu bar app that shows how many iOS simulators are booted. Simulators keep running in the background after Xcode, agents, or scripts finish with them, even when Simulator.app is closed, and they drain the battery.

The menu lists each booted simulator with its OS and how long it has been up, with a **Shut down** button per simulator and **Shut down all**. It has no Dock icon and an optional **Launch at login** toggle. It never shuts anything down on its own.

The count refreshes every 10 seconds while the menu is open and every 3 minutes while it is closed. If the list can't be read, the count shows a `?`.

## Build

Requires macOS 14 or later and Xcode (Xcode 26 or later for the Liquid Glass icon).

```sh
./build.sh
```

This compiles the app, installs it to `~/Applications/SimulatorWatch.app`, and launches it. The app icon is an Icon Composer document in `Icon/AppIcon.icon`.
