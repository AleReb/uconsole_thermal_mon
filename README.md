# uConsole Thermal Monitor

A terminal monitor for the ClockworkPi uConsole with a Raspberry Pi Compute Module 5 (CM5). Track CM5 and RP1 temperatures alongside CPU load, fan activity, and battery power draw. Save readings to CSV to compare workloads and cooling setups across sessions.

**Original author:** [Wander_Menezes](https://forum.clockworkpi.com/u/wander_menezes). He developed the script over several releases so community members could measure and compare results on their own devices. This community fork continues his work with his permission and is freely available to everyone.

## Usage

Open a Linux terminal on your uConsole and run either implementation from the project directory. Both are at version 4.2.

| Implementation | Requirements | Command |
| --- | --- | --- |
| Python | Python 3 with `curses` | `python3 uconsole_thermal_mon.py` |
| Bash | Bash 5 or later | `bash uconsole-thermal-mon-v4.2.sh` |

To explore the interface on a Linux machine without a uConsole, run the Python demo with simulated readings and logging disabled.

```sh
python3 uconsole_thermal_mon.py --demo --no-log
```

Press **Tab** to switch between the overview and detailed power and sensor readings, **l** (lowercase L) to toggle logging, and **q** to quit. If you use a Peltier cooler, press **p** to mark it as ON or OFF in your measurements.

Available readings depend on your hardware and the sensors Linux exposes. The monitor can also use `vcgencmd` to query the Raspberry Pi firmware, `smartctl` (from `smartmontools`) to read NVMe SMART data, and `aiov2_ctl` to query the HackerGadgets AIO v2 board.

## Logging measurements

By default, the display refreshes every second and the monitor logs a sample every five seconds. It writes two CSV files:

- `memory_report.log` contains the main 66-column measurement log.
- `power_report.log` contains detailed power and sensor readings.

The monitor saves both files in the script directory if it is writable. Otherwise, it uses the current working directory.

To compare cooling setups, give each session its own log files. For example, the following command records a session with the fan running. The Bash version accepts the same options.

```sh
python3 uconsole_thermal_mon.py --log-file fan-session.csv --power-log fan-power.csv
```

Use `--no-log` to start with logging disabled or `--help` to see the options for your implementation.

## Original forum posts

- [Wander_Menezes’s discussion of CM5 cooling](https://forum.clockworkpi.com/t/say-no-to-cm5-overheating-in-your-uconsole-a-practical-low-cost-fix/22300/1)
- [The monitoring script shared in that discussion](https://forum.clockworkpi.com/t/say-no-to-cm5-overheating-in-your-uconsole-a-practical-low-cost-fix/22300/8)
- [Trixie update and the 6 °C drop in RP1 temperature Wander_Menezes measured on his device](https://forum.clockworkpi.com/t/say-no-to-cm5-overheating-in-your-uconsole-a-practical-low-cost-fix/22300/53)
- [Version 3.7 and battery monitoring during charging](https://forum.clockworkpi.com/t/new-hacker-gadgets-dual-21700-battery-holder/23216/18)
- [The Python version and the author’s invitation to fork it](https://forum.clockworkpi.com/t/new-hacker-gadgets-dual-21700-battery-holder/23216/167)

## License

Copyright (C) 2026 Wander Menezes. The original source headers license both implementations under the GNU General Public License, version 3 or later (`GPL-3.0-or-later`). The full text of version 3 is included in [LICENSE](LICENSE).
