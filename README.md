# Eclipse WebStation

A practice Driver Station for FTC robots that runs in your browser. Connect to
your Control Hub or Robot Controller, pick an OpMode, and drive with a USB or
Bluetooth gamepad, or with the keyboard when you have no controller. You can
also watch telemetry and battery, and manage robot configurations.

It is meant for practice and testing, **not for official competition use**.

![Eclipse WebStation connected to the simulator](webstation.png)

## Install

On Linux, macOS, and Windows (in Git Bash):

```bash
curl -fsSL https://raw.githubusercontent.com/Tawasaw/EclipseWebStation/main/install.sh | bash
```

Then run:

```bash
eclipse-web-station
```

It opens the web UI in your default browser automatically. If no browser
appears, open `localhost:8740`.
