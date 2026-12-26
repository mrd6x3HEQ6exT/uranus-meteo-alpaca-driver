# Prompt to recreate the Uranus Meteo Sensor driver

**How to use it**

1. Use an AI coding assistant that can create files and run commands on your PC (Claude Code, for example). A plain chat
   works too, but then you run the tests and paste back the results.
2. Work on the PC the sensor is plugged into. Close NINA and Pegasus Unity first, and stop any other driver for the sensor.
3. Copy everything below the line into the assistant. Answer its questions: your setup will differ from the one the
   original was made on.

The facts about the sensor come from Pegasus's command protocol document (v1.2) and from one real sensor with firmware 1.5.
Yours may behave differently, so the prompt tells the assistant to check them on your sensor first.

---

# Task

Build an ASCOM Alpaca driver for the Pegasus Astro Uranus Meteo Sensor, so NINA on the same Windows PC can read it without any
Pegasus software. Work through the steps in order. Don't guess: when something can be checked on this PC or on the sensor, check
it, and say plainly what you could not verify.

## Step 1: Learn about this PC before writing code

Ask me, or find out with read-only commands:

- Windows version, and whether Windows PowerShell 5.1 is there (it is part of Windows 10 and 11).
- NINA version, and whether the ASCOM Platform is installed.
- Metric or imperial units.
- The folder the driver should live in. Don't assume a folder, user name or drive.
- Whether something else already uses TCP port 11111, UDP port 32227 or TCP port 2947.
- What else is connected by USB, above all the mount.

**Find the sensor's COM port; never assume a number.** It differs on every PC and can change after replugging:

```powershell
Get-CimInstance Win32_PnPEntity | Where-Object Name -match '\(COM\d+\)' | Select-Object Name, PNPDeviceID | Format-List
```

The Uranus is the port whose `PNPDeviceID` starts with `USB\VID_03EB&PID_204A`. Show me the list and confirm which one it is. If
none matches, don't try the other ports: ask me to unplug the sensor, list the ports, plug it back in, and list them again. The
port that appears is the sensor; use its IDs. This ID isn't the Uranus's alone: boards with the open-source LUFA USB library's
bootloader have it too. Never open any other port: it could be the mount, and opening it can disturb or move it.

Then talk to the sensor with a small read-only test script. Send `M#` first: if the answer isn't exactly `MS_OK`, close the port, send
nothing else and ask me. Otherwise send each read command from step 2 once, save the exact bytes that come
back (blank lines too) in a text file, and compare them with what is described here. Those recorded replies are the test data for
everything after this. If my firmware answers differently, believe the sensor and tell me what differs.

## Step 2: The sensor

Serial over USB: 115200 baud, 8 data bits, no parity, 1 stop bit, DTR on. Set a write timeout of 1 s, and wait about 300 ms after opening the port. Commands are ASCII
followed by CR LF. A reply is one line with fields separated by `:`, with a dot as the decimal sign whatever the Windows language. One
command takes about 30 ms.

Read commands and their fields, in order:

| Send | Reply starts with | Fields |
|---|---|---|
| `M#` | `MS_OK` | (none; use it to check that a Uranus is answering) |
| `MV` | `MV:` | firmware version |
| `SR` | `SR:` | serial number (text) |
| `MA` | `MS_OK:` | air temperature °C, humidity %, dew point °C, pressure at the site hPa, sea-level pressure hPa, altitude m, sky temperature °C, IR sensor temperature °C, power source, voltage |
| `CI` | `CI:` | clear-sky difference (ambient minus sky, corrected by the sensor) °C, cloud index %, sky temperature, ambient temperature, emissivity |
| `SQ` | `SQ:` | sky quality mag/arcsec², naked-eye limit (NELM), raw full spectrum, raw visual, raw infrared, lux |
| `GP` | `GP:` | fix (0 = none), time (Unix seconds), time zone offset h, latitude, longitude, satellites, field 7, field 8, field 9 |
| `MP` | `MP:` | moon phase, 1 = waxing or 2 = waning, visible %, field 4, field 5 |
| `AS` | `AS:` | astronomical sunrise and sunset (local time, minutes after midnight), moon phase |
| `CF` | `CF:` | the sensor's settings: display units, NMEA on RJ12, display on while polled, NMEA on USB, sleep minutes, sky-quality offset (hundredths), time zone, clear-sky level °C, a time zone number for Pegasus Unity, temperature offset (hundredths), humidity offset %, and in the document also time zone minutes, which firmware 1.5 doesn't send |
| `MN` | `MN:` | memory records used, last record number |

Made-up examples in the right format:

```text
MA -> MS_OK:12.40:55:3.62:1008.30:1013.10:40:-8.15:12.90:0:5.10
CI -> CI:20.55:0:-8.15:12.40:1.00
SQ -> SQ:20.55:5.90:310:250:60:0.0007
GP -> GP:0:26138:0:0.00000:0.00000:0:0:0.00:0        (no position yet)
GP -> GP:3:1893456000:0:10.00000:20.00000:8:0:0.00:0  (with a position)
CF -> CF:0:0:0:0:5:0:0:20:0:0:0
```

Commands that change something. **Send no command that isn't in this document**: others reset the sensor or change its memory or GPS.

| Send | What it does |
|---|---|
| `SQ:1` | Starts a sky-quality measurement; answers `SQ:MSR`. The display goes dark while it measures. |
| `C7:<n>` | Clear-sky level, whole °C. Allow only 5 to 60. |
| `CA:<n>` | Temperature offset, hundredths of a °C. Allow only -1000 to 1000 (±10 °C). |
| `CB:<n>` | Humidity offset, whole %. Allow only -50 to 50. |
| `C4:<n>` | Sky-quality offset, hundredths of a magnitude. Allow only -999 to 999 (±9.99). |

Refuse anything outside these ranges before sending it. The last four come from Pegasus's document and were **never tried on a real sensor**. The document isn't clear on whether a `:` must
follow the number. Send one only when I ask for it on the settings page, then read `CF` back: only the value read back counts. If it
wasn't taken, try once with the `:` at the end, read back again, and report honestly if it still wasn't.

Quirks seen on firmware 1.5. Handle all of them:

- The `CF` reply ends with an extra blank line, and `SQ` sometimes has a blank line in front. Skip blank lines and lines that
  belong to another command, and wait up to 1.5 s for the right one.
- `GP` sends 9 fields where the document lists 8, and `MP` 5 where it lists 3. Accept extra or missing fields at the end, and don't
  claim to know what the undocumented ones mean.
- The document says a fix of 3 is 3D in one place and 1 is "GPS altitude" in another. Count 3 or more as 3D, and 1 only with 4 or more satellites.
- Without a GPS position the sensor sends latitude and longitude 0, a time decades in the past, zeros for `AS`, wrong moon values, and a sea-level
  pressure worked out from a guessed altitude. Treat all of these as "no value". A real position on the equator must still work: only
  latitude **and** longitude both 0 means none.
- Just after power-on the pressure is 0. Reject an `MA` reply whose pressure is outside 300 to 1250 hPa.
- An `SQ` reply of only zeros means nothing was measured since power-on.
- `SQ` repeats its last measurement, however old, also while a new one is running. So the first reply after connecting isn't
  a current value. Give a reading the time its measurement was started, and accept an unchanged reply as a new measurement only 30 s or more
  after `SQ:1`.
- The power source field says 0 (battery) on USB power with the battery taken out. Don't show it.
- While "NMEA on USB" is on (documented for firmware 1.6), the sensor sends `$G....` lines instead of answering. Recognize that and say so in the log.
- The cloud index goes in steps of 5 % and is 0 once the difference reaches the clear-sky level.

## Step 3: What to build

One script, `UranusAlpaca.ps1`, that runs on Windows PowerShell 5.1 with nothing to install and no admin rights. Save it as plain
ASCII: 5.1 misreads other characters in files without a byte-order mark.

**Rules**

- Listen only on `127.0.0.1`, for TCP and UDP. Nothing may be reachable from the network, and Windows Firewall must have nothing to ask.
- Find the sensor by its USB ID at every connection attempt, and check that it answers `M#` with `MS_OK`. Let me choose the port only among those with that
  ID, and check a chosen port's ID again at every attempt: Windows can give its number to another device, such as the mount. If the ID isn't there, don't open it. If several
  ports have the ID and one can't be opened, gives an error or doesn't answer, try the next one.
- Never show an old value as a current one. Measure age with a stopwatch, not the PC's clock, which can jump.
- Never invent a value. "No value" is a normal answer.
- One thread, one loop, and nothing in it may wait long: NINA's requests are answered between readings.

**Reading loop.** Read `GP MA CI SQ MP AS CF MN MV` every 5 s, `GP` first because it decides what other values mean. Start `SQ:1` right after connecting
and then every 5 min, but only after a round without a missed reply.
Give up a round after the first unanswered command, or after two in a row later in the round. After 30 s without an answer, close and reopen the port. When the
sensor is unplugged, write it to the log once and try again every few seconds. A reading expires after 60 s, sky quality after its
measuring interval plus 60 s.

**Alpaca server on TCP 11111** (API version 1; follow the ASCOM Alpaca specification):

- `/management/apiversions`, `/management/v1/description`, `/management/v1/configureddevices`. Make up two new GUIDs as unique IDs and never change them.
- Discovery on UDP 32227: a message containing `alpacadiscovery1` gets `{"AlpacaPort": 11111}` back. Bind to loopback with address reuse, because
  other Alpaca programs share this port. Answer only senders on this PC, and try again every minute if the port isn't available.
- Device 1, `ObservingConditions` number 0, "Uranus Meteo": cloudcover (cloud index), dewpoint, humidity, pressure (at the site, not sea level), skybrightness (lux),
  skyquality, skytemperature, temperature. Always metric: ASCOM asks for it. Rain rate, wind and star FWHM return error 0x400 (not implemented).
  `averageperiod` accepts only 0.
- Device 2, `Switch` number 0, "Uranus Meteo gauges": every other value as a read-only gauge (`canwrite` false, writes return 0x400), and
  the weather values again in the units I chose. Put "Sensor answering" (1/0) and "Seconds since last answer" first.
- Temperature differences (clear-sky difference, clear-sky level, temperature offset) convert to °F with × 1.8 only, without the + 32.
- `interfaceversion`: 1 for ObservingConditions and 2 for Switch. Newer versions need extra members.
- The members every device has: connected, description, driverinfo, driverversion, interfaceversion, name, supportedactions, action, command*.
- Errors: 0x400 not implemented, 0x401 invalid value, 0x402 no value yet, 0x407 not connected, 0x40C action not supported. These come with HTTP status 200;
  a malformed request gets status 400. Parameter names ignore case in GET addresses but not in PUT bodies. Echo `ClientTransactionID` and count up `ServerTransactionID`.

**How NINA behaves** (seen with 3.3):

- If one gauge gives an error while connecting, NINA refuses the whole Switch. So a gauge without a value reads **-9999**, never an error, and its minimum is -9999 too. The exception is "Sensor answering", which always has a value (0 or 1).
- For weather, error 0x402 makes NINA show no value. After other errors it keeps showing the last one.
- NINA reads the gauge names only when it connects. If the units change while it is connected, keep serving the old units until it reconnects, so °F never appears under a °C name.
- NINA connects once. If the driver restarts after a crash, it must come back as "connected".

**Bortle estimate** from the sky quality: 21.76 and darker = 1, 21.6 = 2, 21.3 = 3, 20.8 = 4, 20.3 = 4.5, 19.25 = 5, 18.5 = 6, 18.0 = 7, brighter = 8 (meaning 8 or 9).
No value when the sky quality is under 16, or while the sun is higher than -18° (work it out from the GPS position and the PC's clock; without a
position only the first check applies).

**GPS position for NINA**, the way the open-source gpsd service does it, on TCP 2947:

- Greet with a `VERSION` object. Answer `?DEVICES;`, `?WATCH={...};` and `?POLL;`, and send a `TPV` report after every reading to programs that watch.
- Report a position only when the sensor has a fix and two `GP` replies in a row agree within 0.01°. Report the altitude only with a 3D fix. Otherwise send mode 1 (no fix).
- Leave the time out: it isn't known whether the sensor's time depends on its time zone setting.
- Close connections that send an HTTP request, so a web page can't read the position.
- **Expect this GPS to fail often.** In testing it showed 0 satellites after more than an hour outdoors, while a USB GPS dongle got 7 the same evening. Say clearly on the page
  when there is no position, never fill one in, and tell me to use a separate USB GPS dongle if it doesn't get one. Everything else must work without it.

**Settings page** at `/setup`, and at the setup address of both devices (`/setup/v1/observingconditions/0/setup` and `/setup/v1/switch/0/setup`), so NINA's gear button opens it:

- Live readings, units, reading and sky-quality intervals, cloud averaging, COM port, saving on or off, clear-sky level with a "Sky is clear right now" button, and the three corrections.
- That button fills in the present clear-sky difference minus 1, rounded down, 60 at most, so a clear sky doesn't flicker between 0 and 5 % clouds. Below a difference of 10 °C it says this isn't a clear sky.
- Settings go into a JSON file next to the script. Write it to a second file and swap that in, so a power cut can't leave half a file. Keep a damaged file under another name and use the defaults.
- Before the first change to a setting kept in the sensor, save its original values under the sensor's serial number and offer to restore them.
- Accept changes only from the driver's own page: a random token in the form, and a `Host` header of `127.0.0.1` or `localhost`.

**Charts page** at `/setup/charts`: one line a minute in a CSV file per night (noon to noon), and charts of cloud cover, sky quality, temperature with dew point,
humidity and pressure on the same time axis. Leave gaps where readings are missing. Use no outside libraries. If the file is open in Excel, keep the lines and write them later.

**Install, stop, uninstall** as switches of the script:

- `-Install` puts a shortcut in my Startup folder and "Uranus settings" in the Start menu, then starts the driver. Work out all paths from where the script is.
- Start it without a window: on Windows 10 1809 and later through `conhost.exe --headless powershell.exe ...`, because Windows Terminal otherwise shows its window for a moment.
- The shortcut runs a small watcher that starts the driver as a second process, and starts it again if it crashes or shows no sign of life for 90 s. Wait longer after each quick failure.
- Allow one copy at a time (named mutex). `-Stop` signals a named event, so the driver closes the COM port properly.
- Log to a file next to the script, only when something changes, and keep the file small.

**PowerShell and .NET traps**

- A `SerialPort` whose USB device was unplugged can end the whole program when .NET cleans it up. Call `[GC]::SuppressFinalize($port.BaseStream)` after opening it, and close it yourself.
- Don't call `Flush` on the serial stream: it can wait forever.
- Format and read numbers with the invariant culture, or the driver breaks on PCs with a decimal comma.
- `TcpListener` can start on a port another program already listens on at all addresses. Look at the list of active listeners first.
- Read HTTP requests in pieces and never wait for one client: a program that connects and sends nothing must not hold up the others.

## Step 4: Test it

1. Write a stand-in sensor: a small TCP server that answers with the replies recorded in step 1. Give the driver a test option to use it instead of a COM port. That lets you test
   missing replies, garbage, a sensor that goes silent, and a dropped connection.
2. Test at least: every field of every reply; each quirk above; every Alpaca member with right, wrong and missing parameters; -9999 and 0x402 for old readings; two programs at once; units
   changed while connected; the driver killed and restarted; the PC's clock set back; ports already in use; `-Install`, `-Stop` and `-Uninstall` with a test Startup folder; and that only the read commands and
   `SQ:1` are ever sent unless I save a setting.
3. Show that each test can fail: plant a fault, see the test catch it, then remove the fault.
4. Try it with the real sensor: compare its values with a direct reading, unplug and replug it, and check that the COM port is free after `-Stop`.
5. Tell me how to connect both devices in NINA, and ask me what I see.

## Step 5: Hand it over

Give me the script, a short README with commands that use my real folder, and a list of what was tested and what wasn't. If I want to share it, use an example folder
instead, and leave out my serial number, position and user name. Before sharing the log or the readings, tell me what personal details they hold.
