# Thunk

Knock on your MacBook to run shortcuts. Knock twice to play or pause, three times for
Mission Control, or give single, double and triple knocks any job you like.

Thunk reads the motion sensor hidden inside Apple silicon MacBooks (M2 and newer, plus
M1 Pro and M1 Max), spots the short sharp spike a knock makes, counts how many knocks
came in a row, and runs the action you picked. It lives in the menu bar.

**Download:** [getthunk.vercel.app](https://getthunk.vercel.app)

![Thunk](site/og.png)

## Build it

You need the free Xcode command line tools (`xcode-select --install` if you've never
installed them). Then, from this folder:

```
./build.sh
```

That compiles the app, installs it to Applications, opens it, and leaves `site/Thunk.zip`
ready for the website. If the build fails, the errors are copied to your clipboard.

## Put the download page online

```
./deploy.sh
```

Deploys `site/` (the page plus the zip) to Vercel with the Vercel command line tool. The
first run may ask you to log in.

## What's where

| Path | What it is |
| --- | --- |
| `app/Sources/MotionSensor.swift` | Opens the accelerometer through IOKit and keeps it awake |
| `app/Sources/KnockDetector.swift` | Turns raw motion into single, double and triple knocks |
| `app/Sources/Actions.swift` | Everything a knock can do |
| `app/Sources/AppModel.swift` | Settings, permissions, sensor status |
| `app/Sources/SettingsView.swift` | The settings window (SwiftUI) |
| `app/Sources/AppDelegate.swift` | Menu bar icon, menu and window |
| `site/` | The download page |

## Tuning

The detector's constants are at the top of `KnockDetector.swift`. The settings window has
a live meter that shows how hard each bump registered and where the cutoff sits, which is
the quickest way to tune sensitivity on a particular Mac and desk.

## Credits

The sensor's location, report format and wake-up sequence were worked out by
[olvvier/apple-silicon-accelerometer](https://github.com/olvvier/apple-silicon-accelerometer)
and [chipcolate/yamete](https://github.com/chipcolate/yamete).

## License

[MIT](LICENSE)
