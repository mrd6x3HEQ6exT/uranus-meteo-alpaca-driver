# Uranus Meteo Sensor driver for NINA

An unofficial driver that brings the Pegasus Astro **Uranus Meteo Sensor** into NINA (and other ASCOM Alpaca programs)
without any Pegasus software running. It is a single PowerShell script with nothing else to install.

- **Weather tab:** temperature, humidity, dew point, pressure, sky temperature, cloud cover, sky quality, sky brightness.
- **Switch tab:** 48 read-only gauges with nearly everything else the sensor reports, including a Bortle estimate.
- **Settings page** in the browser: metric or imperial, clear-sky level, corrections, how often it reads.
- **Charts page:** each night's clouds, sky quality, temperature, humidity and pressure.
- **GPS position for NINA**, but read the next section first.

Not made, checked or supported by Pegasus Astro. Free to use and change (MIT license), without any warranty.

## Don't count on the Uranus GPS

The weather and sky-quality readings work well. The GPS doesn't, and in testing it was clearly inferior to a basic USB
GPS dongle:

- **Reception:** outdoors for more than an hour, the Uranus reported 0 satellites and no position. The same evening, a
  small USB dongle got a position with 7 satellites.
- **Reliability:** it did give the right position once, a few days earlier. So it can work, but don't plan a night
  around it.
- **Interference:** Pegasus's manual says noise from USB 3 cables, hubs and cameras can weaken or block the GPS. On a
  telescope, the sensor usually sits right next to that gear.
- **Slow start without the battery:** with the battery removed, the GPS starts from scratch every time it loses power.

This was one sensor with firmware 1.5, not a controlled side-by-side test, so results may vary. Try it under open sky,
away from USB 3 gear. If it has no position after about 15 minutes, **use a separate USB GPS dongle**. The rest of the
driver works without the GPS, except sea-level pressure and the sun and moon values, which need it. Without a position,
Bortle can also show up too early in twilight.

## What you need

- Windows 10 or 11, on the same PC that runs NINA. The driver can't be reached from another PC.
- The Uranus, plugged into that PC with a USB cable that carries data, not only power.
- NINA 3. Tested with 3.3 (nightly #069), on a PC that also has the ASCOM Platform.

No admin rights, no Pegasus software and no COM port number are needed.

## Install

1. Download `UranusAlpaca-1.5.1.zip` from the
   [latest release](https://github.com/mrd6x3HEQ6exT/uranus-meteo-alpaca-driver/releases/latest).
2. Right-click it, choose **Extract All** and change the destination to `C:\UranusDriver`. Check that
   `C:\UranusDriver\UranusAlpaca.ps1` is there afterwards. The driver runs from that folder and keeps its settings and
   readings there, so the folder has to stay. Another folder works too (not under Program Files, where the driver can't
   write): change the path in the commands below.
3. Close Pegasus Unity and any other program that uses the Uranus. Only one program can use it at a time.
4. Open **Windows PowerShell** from the Start menu and run:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\UranusDriver\UranusAlpaca.ps1" -Install
   ```

   This starts the driver now, without a window, and every time you sign in to Windows. A second small copy watches it
   and starts it again if it ever stops by itself.
5. Open **Uranus settings** from the Start menu. The page should show live readings after a few seconds.

## Connect it in NINA

1. **Equipment > Weather:** refresh the list, pick **Uranus Meteo** and connect.
2. **Equipment > Switch:** refresh the list, pick **Uranus Meteo gauges** and connect.
3. For the GPS position (see the warning above): **Options > Equipment**, set **GNSS source** to **GPSD**, host
   `127.0.0.1`, port `2947`. Then press the GPS button next to the latitude under **Options > General**. Older NINA
   versions may not offer GPSD.

If NINA doesn't list the devices, pick its "Alpaca ... Static IP" entry and enter `127.0.0.1`, port `11111`, device `0`.

## COM ports

Every PC gives the Uranus its own COM port number, and that number can change. The driver doesn't care: it finds the sensor
by its USB ID (`VID_03EB`, `PID_204A`) and never opens a port without that ID, such as the mount's. A few hobby boards can
have the same ID, so it goes on only if the device answers like a Uranus.

- The port it uses is shown at the top of the settings page and in `UranusAlpaca.log` in the driver's folder.
- With more than one Uranus plugged in, pick one under **COM port** on the settings page. Only ports with
  the Uranus's USB ID are offered. If Windows gives the sensor another number later, pick it again.
- To list the ports yourself:

  ```powershell
  Get-CimInstance Win32_PnPEntity | Where-Object Name -match '\(COM\d+\)' | Select-Object Name, PNPDeviceID | Format-List
  ```

## Settings worth knowing

| Setting | What it does |
|---|---|
| Units | Metric or imperial for the pages, the charts, the readings files and the Switch tab. **Disconnect and connect the Switch in NINA after a change.** The Weather tab always stays metric, because that is what ASCOM and NINA expect. |
| Clear-sky level | How much colder than the air the sky must be to count as 0 % clouds. If a clear night shows clouds, click **Sky is clear right now** while it is clear, then **Save**. |
| Average the cloud cover | Smooths the cloud cover over some minutes. 0 = off. |
| Corrections | Adjusts temperature, humidity and sky quality to match an instrument you trust. |
| Sky quality every | 5 minutes by default. The sensor's display goes dark while it measures. |
| Save the readings | One line a minute in `UranusReadings`, for the charts and Excel. On by default. |

The clear-sky level and the corrections are stored **in the sensor itself**. They are sent only when you change them and
click **Save**. The original values are kept, and **Restore the sensor's original values** puts them back.

## When something doesn't work

`UranusAlpaca.log` in the driver's folder says what the driver is doing.

| What you see | What to do |
|---|---|
| `Uranus sensor not found` | Unplug the sensor, wait 10 seconds and plug it back in. Try another USB cable, one that carries data. |
| `No Uranus is on COM...` | A port was picked on the settings page and the sensor isn't there now. Set **COM port** to **Automatic**. |
| `the port could not be opened (another program has it?)` | Close Pegasus Unity or whatever else uses the sensor. |
| `No answer from the Uranus` | Unplug the sensor and plug it back in. If the port named there isn't the Uranus's, set **COM port** to **Automatic**. |
| `is sending GPS text (NMEA) on USB` | The sensor's "NMEA on USB" output is on, and it doesn't answer while it is. It has to be turned off in the sensor, for example with Pegasus Unity. |
| `Port 11111 is already in use` | Another Alpaca program has that port. Use the command below the table. |
| A gauge reads **-9999** | It has no value right now. That is normal for the GPS, sea-level pressure, sun and moon gauges until the GPS works. |
| No sky quality yet | The first value comes about a minute after connecting, then every 5 minutes. |
| No Bortle value | It is shown only when the sky is dark. |
| Your antivirus or company policy blocks it | The driver is a PowerShell script that starts without a window, and some security software dislikes that. The whole script is readable, so check it yourself before you allow it. |

To move the driver to another port, run this, then refresh the lists in NINA and pick both devices again. If you
enter the address by hand, use port `11112`:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\UranusDriver\UranusAlpaca.ps1" -Install -Port 11112
```

**Updating the sensor's firmware:** stop the driver first, because it holds the COM port. In update mode the sensor may get
a different COM port number.

## Stop or remove it

Stop it until the next sign-in:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\UranusDriver\UranusAlpaca.ps1" -Stop
```

Start it again: run the `-Install` command from above. Your settings are kept.

Remove it from Windows. The folder with the settings and readings stays; delete it yourself if you don't want it:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\UranusDriver\UranusAlpaca.ps1" -Uninstall
```

## Privacy and safety

- It listens only on `127.0.0.1`, so nothing on the network can reach it. It never goes online.
- It never resets the sensor or changes its GPS or memory. The one thing it starts by itself is a sky-quality measurement.
- Readings older than about a minute are no longer given out (sky quality: 6 minutes), so an unplugged sensor can't look
  like a clear sky.
- Don't use it as the only thing that protects your equipment from rain. The Uranus has no rain or wind sensor.
- The settings and readings files stay on your PC. `UranusAlpaca.log` and the file with the original values contain your
  sensor's serial number, so look at them before you share them.

## What was tested, and what wasn't

**Tested:** one Uranus with firmware 1.5 on Windows, with NINA 3.3 nightly #069: both devices, unplugging and replugging,
imperial units, charts, and one GPS position taken over by NINA. Automated tests cover the rest against a stand-in
sensor. Version 1.5.1 only adds stricter COM port checks to the tested 1.5; they were tested with
made-up port lists, not yet with a real sensor.

**Not tested:**

- Other firmware versions, and more than one Uranus on one PC.
- Changing the clear-sky level or the corrections on a real sensor. The driver reads each one back and says if the sensor
  didn't take it.
- ASCOM's conformance checker, and programs other than NINA.

GPS fields 7 to 9 and moon fields 4 and 5 are shown as they come: the sensor sends more fields than Pegasus's document lists.

## Build your own

[RECREATE-PROMPT.md](RECREATE-PROMPT.md) is a detailed prompt for an AI coding assistant. It describes the sensor's
commands, its quirks, how NINA connects and how to test, so you can rebuild the driver or make your own version. This driver
was itself written with an AI assistant (Claude).

*Pegasus Astro and Uranus Meteo Sensor are names of their owner and are used here only to say what the driver works with.*
