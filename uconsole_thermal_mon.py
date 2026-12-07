#!/usr/bin/env python3
# uConsole CM5 HW Monitor v4.1 — interface no estilo btop (curses, gráficos em braille)
# Copyright (C) 2026 Wander Menezes
# Licensed under the GNU General Public License v3.0 or later.
"""
uConsole CM5 HW Monitor — CPU, temperaturas, bateria, fan/Peltier, NVMe SMART, PCIe e AIO v2 num painel de terminal.

Versão em Python do uconsole-thermal-mon.sh v3.7, com a mesma interface dos monitores de rádio
(MMDVM / Airband): painéis com borda arredondada, gráficos de histórico em braille e barras coloridas.

Mantém do v3.7:
  * as mesmas leituras (sysfs, /proc, vcgencmd, smartctl, aiov2_ctl --watch);
  * o mesmo CSV (memory_report.log, mesmas 66 colunas e formatos), para não quebrar suas análises;
  * as mesmas variáveis de ambiente (INTERVAL, SMART_INTERVAL, AIOV2_INTERVAL, AIOV2_TIMEOUT, LOG_INTERVAL,
    LOG_FILE, LOG_ENABLED, SPARK_LEN) e a tecla p para o Peltier.

Novo:
  * histórico em gráfico de CPU, temperaturas (CPU e RP1), potência da bateria e fan;
  * SMART e aiov2_ctl rodam em segundo plano (a tela não trava mais 2 s esperando o --watch);
  * tempo estimado de bateria, flags do vcgencmd get_throttled por extenso, uso por núcleo;
  * --demo para ver a tela sem o uConsole.
  * v4.1 — página 2 (Tab): tudo de energia (bateria completa, entradas USB/AC, trilhos do PMIC do CM5 com
    V/A/W, contabilidade da sessão: Wh, mAh, média, pico, %/h) e todos os sensores de temperatura
    (zonas térmicas, hwmon, IIO, bateria, PMIC) com mínimo/máximo; CSV extra power_report.log.

Requisitos: Python 3 (só biblioteca padrão). Opcionais: vcgencmd, smartctl (sudo NOPASSWD), aiov2_ctl.

Uso:
  ./uconsole_thermal_mon.py                    # 1 s por atualização, CSV a cada 5 s, na pasta do script
  ./uconsole_thermal_mon.py -i 2 --no-log
  LOG_FILE=~/thermal.csv ./uconsole_thermal_mon.py
  ./uconsole_thermal_mon.py --demo             # dados simulados
"""

import argparse
import collections
import csv
import curses
import glob
import io
import math
import os
import random
import re
import shutil
import subprocess
import threading
import time

VERSION = "4.2"
ROOT = os.environ.get("UCMON_ROOT", "")        # testes: árvore /sys falsa

CSV_HEADER = ("timestamp,epoch,uptime,cpu_usage_pct,load_1m,load_5m,load_15m,cpu_cores,cpu_freq_mhz,cpu_governor,"
              "ram_usage_pct,ram_used_gb,ram_total_gb,cpu_temp_c,gpu_temp_c,gpu_temp_source,nvme_temp_c,"
              "radio_temperatures,thermal_trend,throttle,gpu_clocks,battery_capacity_pct,battery_name,power_source,"
              "battery_status,battery_voltage_v,battery_current_a,battery_power_w,battery_energy_or_charge,"
              "battery_reported_health,battery_soc_status,fan_pct,fan_device,fan_type,fan_state_raw,fan_status,"
              "fan_on_time,fan_duty_pct,aiov2_gps,aiov2_lora,aiov2_sdr,aiov2_usb,aiov2_power,aiov2_raw,nvme_device,"
              "nvme_health,nvme_smart_temp_c,nvme_endurance_used_pct,nvme_spare,nvme_data_read,nvme_data_written,"
              "nvme_power_on_hours,nvme_unsafe_shutdowns,nvme_media_errors,nvme_log_entries,nvme_critical_warning,"
              "hwmon_sensors,pcie_links,screen_state,screen_brightness,screen_brightness_max,radio_decoders_active,"
              "is_charging,fan_rpm,rp1_thermal_trend,peltier_state_manual")
CSV_COLS = CSV_HEADER.split(",")

DECODERS = ["dsd-fme", "dsdplus", "digiham", "m17-mod", "direwolf", "multimon-ng", "rtl_fm", "sdrangel",
            "rtl_tcp", "rtl_power", "hackrf_sweep", "hackrf_transfer", "readsb", "dump1090", "dump1090-fa"]
SCRIPTS = ["mmdvm_monitor.py", "airband_monitor.py", "adsb_radar.py"]

THROTTLE_BITS = [(0, "under-voltage"), (1, "freq capped"), (2, "throttled"), (3, "soft temp limit")]

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


# ───────────────────────────── utilidades ─────────────────────────────

def clamp(v, lo=0.0, hi=1.0):
    return lo if v < lo else hi if v > hi else v


SCRIPT_DIR = os.path.dirname(os.path.realpath(__file__))


def log_path(name):
    """Nome sem pasta (o padrão) → na pasta do script; sem permissão lá, na pasta atual.
    Caminho com pasta → como foi passado."""
    name = os.path.expanduser(name)
    if not name or os.sep in name:
        return name
    base = SCRIPT_DIR if os.access(SCRIPT_DIR, os.W_OK) else os.getcwd()
    return os.path.join(base, name)


def give_back(path):
    """Rodando com sudo: o arquivo novo fica com o usuário que chamou o sudo, não com o root."""
    uid, gid = os.environ.get("SUDO_UID"), os.environ.get("SUDO_GID")
    if os.geteuid() == 0 and uid and gid:
        try:
            os.chown(path, int(uid), int(gid))
        except OSError:
            pass


def P(path):
    """Caminho no sistema real ou, nos testes, na árvore UCMON_ROOT."""
    return ROOT + path if ROOT else path


def read_sys(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def num(s):
    try:
        return float(s)
    except (TypeError, ValueError):
        return None


def f1(v):
    return "N/A" if v is None else f"{v:.1f}"


def fmt_seconds(s):
    s = int(s)
    return f"{s // 3600}h{(s % 3600) // 60:02d}min"


def fmt_hours(h):
    m = int(round(max(0.0, h) * 60))
    return f"{m // 60}h{m % 60:02d}min"


def fmt_uptime():
    up = num(read_sys("/proc/uptime").split(" ")[0] if read_sys("/proc/uptime") else 0) or 0
    up = int(up)
    return f"{up // 3600:02d}:{(up % 3600) // 60:02d}:{up % 60:02d}"


def status_temp_short(t):
    if t is None:
        return "N/A"
    if t < 40:
        return "OK cool"
    if t < 50:
        return "OK warm"
    if t < 60:
        return "ATT warm"
    if t < 70:
        return "BAD hot"
    return "CRIT"


def temp_grade(t):
    if t is None:
        return "dim"
    return "coldblue" if t < 32 else "green" if t < 42 else "purple" if t < 50 else "orange"


def trend_rate(trend):
    m = re.search(r"[-+]?\d+(?:\.\d+)?", trend or "")
    return float(m.group(0)) if m else None


def trend_grade(trend):
    if trend == "stable":
        return "green"
    r = trend_rate(trend)
    if r is None:
        return "dim"
    return "coldblue" if r < 0 else "green" if abs(r) < 1 else "purple" if abs(r) < 3 else "orange"


def status_soc_short(cap):
    c = num(cap)
    if c is None:
        return "N/A"
    return "OK high" if c >= 80 else "OK norm" if c >= 40 else "ATT charge" if c >= 20 else "BAD low" if c >= 10 else "CRIT"


def health_from_energy(full, design):
    f, d = num(full), num(design)
    if f is None:
        return "N/A"
    if d and d > 0:
        h = min(100.0, f / d * 100)
        tag = "OK" if h >= 90 else "OK wear" if h >= 80 else "ATT" if h >= 70 else "BAD"
        return f"{tag} {h:.0f}%"
    return f"{f / 1e6:.1f}Wh"


def sparkline(vals):
    if not vals:
        return ""
    blocks = "▁▂▃▄▅▆▇█"
    mn, mx = min(vals), max(vals)
    r = max(0.1, mx - mn)
    return "".join(blocks[int(clamp((v - mn) / r * 7 + 0.5, 0, 7))] for v in vals)


class Trend:
    """Taxa de variação em °C/min numa janela de 30 s (mesma regra do v3.7)."""

    def __init__(self, window=30):
        self.window = window
        self.pts = collections.deque()
        self.text = "baseline"

    def add(self, v, now):
        if v is None:
            self.text = "N/A"
            return self.text
        self.pts.append((now, v))
        while len(self.pts) > 1 and self.pts[0][0] < now - self.window:
            self.pts.popleft()
        if len(self.pts) < 2:
            self.text = "baseline"
            return self.text
        (t0, v0), (t1, v1) = self.pts[0], self.pts[-1]
        if t1 - t0 < 1:
            self.text = "stable"
            return self.text
        rate = (v1 - v0) / (t1 - t0) * 60
        self.text = "stable" if -0.15 < round(rate, 1) < 0.15 else f"{rate:.1f}C/min (30s)"
        return self.text


# ───────────────────────────── leituras ─────────────────────────────

def thermal_by_type(pattern):
    rx = re.compile(pattern)
    for z in sorted(glob.glob(P("/sys/class/thermal/thermal_zone*"))):
        if not rx.search(read_sys(z + "/type")):
            continue
        v = num(read_sys(z + "/temp"))
        if v is not None:
            return v / 1000
    return None


def temp_cpu():
    t = thermal_by_type("cpu|soc|package")
    if t is not None:
        return t
    best = None
    for z in glob.glob(P("/sys/class/thermal/thermal_zone*/temp")):
        v = num(read_sys(z))
        if v is not None and v > 1000:
            best = max(best or -1e9, v / 1000)
    return best


def hwmon_temps():
    """[(nome, rótulo, °C)] de todos os hwmon."""
    out = []
    for f in sorted(glob.glob(P("/sys/class/hwmon/hwmon*/temp*_input"))):
        d = os.path.dirname(f)
        name = read_sys(d + "/name") or os.path.basename(d)
        label = read_sys(f[:-6] + "_label")
        v = num(read_sys(f))
        if v is not None:
            out.append((name, label, v / 1000))
    return out


def temp_gpu(cpu_t, hw):
    t = thermal_by_type("gpu|v3d")
    if t is not None:
        return t, "dedicated"
    for name, label, v in hw:
        if re.search(r"gpu|v3d", f"{name} {label}", re.I):
            return v, "dedicated"
    if cpu_t is not None:
        return cpu_t, "*"            # Pi 5/CM5: V3D faz parte do SoC, sem zona própria
    return None, ""


def radio_temp_summary(hw):
    rx = re.compile(r"rtl|sdr|lora|gps|radio|wifi|wlan|mt7\d+", re.I)
    parts = [f"{label or name} {v:.1f}C" for name, label, v in hw if rx.search(f"{name} {label}")]
    return ", ".join(parts) if parts else "N/A (no radio thermal sensor)"


def temp_nvme(hw):
    for name, _label, v in hw:
        if "nvme" in name:
            return v
    return None


def sensors_list(hw):
    seen, out = set(), []
    for name, _label, v in hw:
        key = f"{name} {v:.1f}"
        if key in seen or v < 0:
            continue
        seen.add(key)
        out.append((name, v, status_temp_short(v)))
        if len(out) >= 7:
            break
    return out


def cpu_freq():
    v = num(read_sys(P("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq")))
    return int(v / 1000) if v else None


def cpu_governor():
    return read_sys(P("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor")) or "N/A"


def ram_info():
    mem = {}
    for ln in read_sys("/proc/meminfo").splitlines():
        k, _, v = ln.partition(":")
        mem[k] = num(v.split()[0]) if v.split() else None
    tot, av = mem.get("MemTotal") or 1, mem.get("MemAvailable") or 0
    used = tot - av
    return used / tot * 100, used / 1048576, tot / 1048576


class CpuStat:
    def __init__(self):
        self.prev = {}

    def sample(self):
        """(uso total %, [uso por núcleo %])"""
        res = {}
        for ln in read_sys("/proc/stat").splitlines():
            if not ln.startswith("cpu"):
                break
            p = ln.split()
            v = [int(x) for x in p[1:9]]
            idle = v[3] + v[4]
            tot = sum(v)
            pt, pi = self.prev.get(p[0], (tot, idle))
            dt = tot - pt
            res[p[0]] = 100.0 * (dt - (idle - pi)) / dt if dt > 0 else 0.0
            self.prev[p[0]] = (tot, idle)
        cores = [res[k] for k in sorted(res, key=lambda k: int(k[3:]) if k[3:].isdigit() else -1) if k != "cpu"]
        return res.get("cpu", 0.0), cores


def vcgencmd(*args):
    exe = shutil.which("vcgencmd")
    if not exe:
        return None
    try:
        return subprocess.run([exe] + list(args), capture_output=True, text=True, timeout=2).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return None


def throttle_info():
    out = vcgencmd("get_throttled")
    if out is None:
        return "N/A no-vcgencmd", []
    code = out.partition("=")[2]
    if not code:
        return "N/A CHECK", []
    try:
        v = int(code, 16)
    except ValueError:
        return f"{code} CHECK", []
    flags = []
    for bit, name in THROTTLE_BITS:
        if v >> bit & 1:
            flags.append((name, "now"))
        elif v >> (bit + 16) & 1:
            flags.append((name, "since boot"))
    return ("0x0 OK" if v == 0 else f"{code} CHECK"), flags


def gpu_clocks():
    res = {}
    for k in ("v3d", "core"):
        out = vcgencmd("measure_clock", k) or ""
        if out.startswith("frequency"):
            try:
                res[k] = str(int(int(out.partition("=")[2]) / 1e6))
            except ValueError:
                pass
    return f"V3D {res.get('v3d', 'N/A')}MHz CORE {res.get('core', 'N/A')}MHz"


def pcie_lines():
    out = []
    for d in sorted(glob.glob(P("/sys/bus/pci/devices/*"))):
        sp, wd = read_sys(d + "/current_link_speed"), read_sys(d + "/current_link_width")
        if not sp and not wd:
            continue
        out.append(f"{os.path.basename(d):<12} {sp or '?'} x{wd or '?'}")
        if len(out) >= 4:
            break
    return out or ["N/A"]


def screen_info():
    for f in sorted(glob.glob(P("/sys/class/backlight/*/bl_power"))):
        d = os.path.dirname(f)
        return ("ON" if read_sys(f) == "0" else "OFF", read_sys(d + "/brightness") or "N/A",
                read_sys(d + "/max_brightness") or "N/A")
    return "N/A", "N/A", "N/A"


def radio_decoders():
    found = []
    for pd in glob.glob("/proc/[0-9]*"):
        comm = read_sys(pd + "/comm")
        if comm in DECODERS:
            found.append(comm)
        elif comm.startswith("python"):
            try:
                with open(pd + "/cmdline", "rb") as f:
                    cmd = f.read().decode("utf-8", "replace")
            except OSError:
                continue
            for s in SCRIPTS:
                if s in cmd:
                    found.append(s[:-3])
    order = DECODERS + [s[:-3] for s in SCRIPTS]
    return ",".join(sorted(set(found), key=order.index)) or "none"


def find_battery():
    for p in sorted(glob.glob(P("/sys/class/power_supply/*"))):
        if read_sys(p + "/type") == "Battery":
            return p
    return None


def ac_online():
    for p in glob.glob(P("/sys/class/power_supply/*")):
        if read_sys(p + "/type") in ("Mains", "USB", "USB_C", "USB_PD", "AC") and read_sys(p + "/online") == "1":
            return True
    return False


def battery_info():
    """Mesmos campos do v3.7 + números para a tela."""
    b = find_battery()
    if not b:
        return dict(cap="BAT N/A", name="", src="", stat="", volt="", curr="", pwr="", eng="", health="", soc="",
                    pct=None, w=None, hours=None)
    rd = lambda k: read_sys(f"{b}/{k}")
    cap = rd("capacity") or "N/A"
    stat = rd("status") or "Unknown"
    vr, cr, pr = num(rd("voltage_now")), num(rd("current_now")), num(rd("power_now"))
    mode = "energy"
    en, ef, ed = rd("energy_now"), rd("energy_full"), rd("energy_full_design")
    if not en or not ef:
        mode = "charge"
        en, ef, ed = rd("charge_now"), rd("charge_full"), rd("charge_full_design")
    volt = f"{vr / 1e6:.2f}" if vr is not None else "N/A"
    curr = f"{cr / 1e6:.2f}" if cr is not None else "N/A"
    if pr and pr > 0:
        w = pr / 1e6
    elif vr is not None and cr is not None:
        w = round(vr / 1e6, 2) * round(cr / 1e6, 2)
    else:
        w = None
    pwr = f"{w:.2f}" if w is not None else "N/A"
    eng, health, hours = "N/A", "N/A", None
    n_, f_ = num(en), num(ef)
    if n_ is not None and f_ is not None:
        unit = "Wh" if mode == "energy" else "Ah"
        eng = f"{n_ / 1e6:.2f}/{f_ / 1e6:.2f}{unit}"
        health = health_from_energy(ef, ed)
        if w and abs(w) > 0.05:
            wh_now = n_ / 1e6 if mode == "energy" else n_ / 1e6 * (vr / 1e6 if vr else 3.7)
            wh_full = f_ / 1e6 if mode == "energy" else f_ / 1e6 * (vr / 1e6 if vr else 3.7)
            if stat == "Discharging":
                hours = wh_now / abs(w)
            elif stat == "Charging":
                hours = (wh_full - wh_now) / abs(w)
    return dict(cap=cap, name=os.path.basename(b), src="USB-C" if ac_online() else "BAT", stat=stat, volt=volt,
                curr=curr, pwr=pwr, eng=eng, health=health, soc=status_soc_short(cap), pct=num(cap), w=w, hours=hours)


def fan_rpm():
    for f in sorted(glob.glob(P("/sys/class/hwmon/hwmon*/fan*_input"))):
        v = read_sys(f)
        if v.isdigit():
            return v
    return "N/A"


class Fan:
    def __init__(self):
        self.on_s = self.tot_s = 0.0
        self.last = None

    def sample(self, now):
        dt = 0.0 if self.last is None else min(10.0, now - self.last)
        self.last = now
        for dev in sorted(glob.glob(P("/sys/class/thermal/cooling_device*"))):
            typ = read_sys(dev + "/type")
            if not re.search(r"fan", typ, re.I):
                continue
            cur = int(num(read_sys(dev + "/cur_state")) or 0)
            mx = int(num(read_sys(dev + "/max_state")) or 0) or 255
            self.tot_s += dt
            if cur > 0:
                self.on_s += dt
            duty = self.on_s / self.tot_s * 100 if self.tot_s > 0 else 0.0
            return dict(pct=f"{cur / mx * 100:.0f}", dev=os.path.basename(dev), type=typ, pwm=f"{cur}/{mx}",
                        stat="on" if cur > 0 else "off", time=fmt_seconds(self.on_s), duty=f"{duty:.0f}")
        return dict(pct="N/A", dev="not detected", type="--", pwm="--", stat="off", time="0h00min", duty="0")


class Background(threading.Thread):
    """Roda uma função lenta (SMART, aiov2_ctl) de tempos em tempos, sem travar a tela."""

    def __init__(self, fn, interval, initial):
        super().__init__(daemon=True)
        self.fn, self.interval, self.value = fn, interval, initial
        self.updated = 0.0
        self.kick = threading.Event()

    def run(self):
        while True:
            try:
                self.value = self.fn()
                self.updated = time.time()
            except Exception as exc:       # nunca derruba o painel
                self.value = dict(self.value, error=str(exc)) if isinstance(self.value, dict) else self.value
            self.kick.wait(self.interval)
            self.kick.clear()


SMART_NA = dict(dev="N/A", health="unable to read SMART", temp="N/A", used="N/A", spare="N/A", read="N/A",
                written="N/A", hours="N/A", unsafe="N/A", media="N/A", log="N/A", crit="N/A")


def smart_read():
    exe = shutil.which("smartctl") or "smartctl"
    for dev in ("/dev/nvme0", "/dev/nvme0n1"):
        if not os.path.exists(dev):
            continue
        tries = [[exe, "-a", dev]] if os.geteuid() == 0 else [["sudo", "-n", exe, "-a", dev], [exe, "-a", dev]]
        out = ""
        for cmd in tries:
            try:
                out = subprocess.run(cmd, capture_output=True, text=True, timeout=15).stdout
            except (OSError, subprocess.TimeoutExpired):
                out = ""
            if "SMART/Health Information" in out:
                break
        if "SMART/Health Information" not in out:
            continue

        def field(label, digits=True):
            m = re.search(rf"^{re.escape(label)}:?\s*(.*)$", out, re.M)
            if not m:
                return "N/A"
            v = m.group(1).strip()
            return re.sub(r"[^0-9]", "", v) or "N/A" if digits else v

        def bracket(label):
            m = re.search(rf"^{re.escape(label)}.*\[(.*?)\]", out, re.M)
            return m.group(1) if m else "N/A"

        m = re.search(r"SMART overall-health[^:]*:\s*(.*)", out)
        return dict(dev=dev, health=m.group(1).strip() if m else "N/A", temp=field("Temperature"),
                    used=field("Percentage Used"),
                    spare=f"{field('Available Spare')}/{field('Available Spare Threshold')}",
                    read=bracket("Data Units Read"), written=bracket("Data Units Written"),
                    hours=field("Power On Hours"), unsafe=field("Unsafe Shutdowns"),
                    media=field("Media and Data Integrity Errors"), log=field("Error Information Log Entries"),
                    crit=field("Critical Warning", digits=False))
    return dict(SMART_NA)


AIO_NA = dict(gps="N/A", lora="N/A", sdr="N/A", usb="N/A", power="N/A", raw="not available")


def aiov2_read(timeout):
    exe = shutil.which("aiov2_ctl")
    if not exe:
        return dict(AIO_NA, raw="aiov2_ctl not installed")
    try:
        out = subprocess.run([exe, "--watch"], capture_output=True, text=True, timeout=timeout).stdout
    except subprocess.TimeoutExpired as exc:            # --watch não termina sozinho: usa o que veio
        out = exc.stdout or b""
        out = out.decode("utf-8", "replace") if isinstance(out, bytes) else out
    except OSError as exc:
        return dict(AIO_NA, raw=str(exc))
    text = ANSI_RE.sub("", out.replace("\r", "\n"))
    if not text.strip():
        return dict(AIO_NA, raw="no watch output")

    def state(key):
        # a ocorrência mais recente na janela; "LO" é substring de "LORA", por isso o padrão exige a chave
        ms = re.findall(rf"{key}[\s:=_-]*(ON|OFF|UNKNOWN|HI|LO)", text, re.I)
        v = ms[-1].upper() if ms else "N/A"
        return {"HI": "ON", "LO": "OFF"}.get(v, v)

    pw = re.findall(r"[-+]?\d+(?:\.\d+)?\s*W", text)
    lines = [ln for ln in text.splitlines() if ln.strip()]
    return dict(gps=state("GPS"), lora=state("LORA"), sdr=state("SDR"), usb=state("USB"),
                power=pw[-1].replace(" ", "") if pw else "N/A", raw=lines[-1] if lines else text)


# ───────────────────────────── energia e sensores extras ─────────────────────────────

def power_supplies():
    """Todas as fontes de /sys/class/power_supply: {name, type, a{atributo: texto}}.
    Lê o uevent (uma leitura só: no AXP cada arquivo pode virar uma consulta I2C); sem ele, arquivo por arquivo."""
    out = []
    for p in sorted(glob.glob(P("/sys/class/power_supply/*"))):
        a = {}
        for ln in read_sys(p + "/uevent").splitlines():
            k, _, v = ln.partition("=")
            if k.startswith("POWER_SUPPLY_"):
                a[k[13:].lower()] = v.strip()
        if not a:
            try:
                names = os.listdir(p)
            except OSError:
                names = []
            for f in names:
                fp = os.path.join(p, f)
                if f in ("uevent", "subsystem", "device", "power", "hwmon0") or not os.path.isfile(fp):
                    continue
                v = read_sys(fp)
                if v and len(v) < 80:
                    a[f] = v
        out.append(dict(name=os.path.basename(p), type=a.get("type", ""), a=a))
    return out


def _u(a, k, div=1e6):
    v = num(a.get(k))
    return None if v is None else v / div


def bat_detail(a):
    """Linhas (rótulo, texto) com tudo o que o driver da bateria expõe."""
    rows = []

    def add(lab, txt):
        if txt not in (None, "", "N/A"):
            rows.append((lab, txt))

    model = " ".join(x for x in (a.get("manufacturer"), a.get("model_name")) if x)
    add("Model", model)
    add("Technology", a.get("technology"))
    add("Status", " · ".join(x for x in (a.get("status"), a.get("capacity_level")) if x))
    add("Driver health", a.get("health"))
    v, ocv = _u(a, "voltage_now"), _u(a, "voltage_ocv")
    vmin, vmax = _u(a, "voltage_min_design"), _u(a, "voltage_max_design")
    add("Voltage", f"{v:.3f} V" if v is not None else None)
    add("Open-circuit", f"{ocv:.3f} V" if ocv is not None else None)
    if vmin is not None or vmax is not None:
        add("Design range", f"{vmin or 0:.2f}–{vmax or 0:.2f} V")
    i, iav = _u(a, "current_now"), _u(a, "current_avg")
    add("Current", f"{i:+.3f} A" if i is not None else None)
    add("Current avg", f"{iav:+.3f} A" if iav is not None else None)
    p = _u(a, "power_now")
    if p is None and v is not None and i is not None:
        p = v * i
    add("Power", f"{abs(p):.2f} W" if p is not None else None)
    for kind, unit in (("energy", "Wh"), ("charge", "Ah")):
        n, f, d = _u(a, f"{kind}_now"), _u(a, f"{kind}_full"), _u(a, f"{kind}_full_design")
        if n is None and f is None:
            continue
        add(kind.capitalize(), f"{n or 0:.2f} / {f or 0:.2f} {unit}" + (f"  (design {d:.2f})" if d else ""))
        if f and d:
            add("Wear", f"{max(0.0, 100 - f / d * 100):.1f}%  (capacity {f / d * 100:.0f}% of design)")
        break
    add("Cycles", a.get("cycle_count"))
    cc = _u(a, "charge_counter")
    add("Charge counter", f"{cc:.3f} Ah" if cc is not None else None)
    ccc, cccm = _u(a, "constant_charge_current"), _u(a, "constant_charge_current_max")
    if ccc is not None:
        add("Charge current", f"{ccc:.2f} A" + (f" (max {cccm:.2f} A)" if cccm else ""))
    ccv, ccvm = _u(a, "constant_charge_voltage"), _u(a, "constant_charge_voltage_max")
    if ccv is not None:
        add("Charge voltage", f"{ccv:.2f} V" + (f" (max {ccvm:.2f} V)" if ccvm else ""))
    ilim = _u(a, "input_current_limit")
    add("Input limit", f"{ilim:.2f} A" if ilim is not None else None)
    t = _u(a, "temp", 10)
    add("Battery temp", f"{t:.1f} °C" if t is not None else None)
    for k, lab in (("time_to_empty_now", "Time to empty"), ("time_to_empty_avg", "Empty (avg)"),
                   ("time_to_full_now", "Time to full")):
        s = num(a.get(k))
        if s:
            add(lab, fmt_hours(s / 3600) + " (driver)")
    return rows


def input_list(ps):
    """Fontes de entrada (USB, AC…): online, V, A, W, limites."""
    out = []
    for s in ps:
        if s["type"] == "Battery":
            continue
        a = s["a"]
        v, i = _u(a, "voltage_now"), _u(a, "current_now")
        w = _u(a, "power_now")
        if w is None and v is not None and i is not None:
            w = v * i
        ut = a.get("usb_type", "")
        m = re.search(r"\[(\w+)\]", ut)
        out.append(dict(name=s["name"], type=s["type"], online=a.get("online", "?"), v=v, i=i, w=w,
                        imax=_u(a, "current_max"), ilim=_u(a, "input_current_limit"),
                        usb=m.group(1) if m else ut.split(" ")[0] if ut else ""))
    return out


PMIC_RE = re.compile(r"^\s*(\S+?)_([AV])\s+(?:current|volt)\(\d+\)=([-\d.]+)[AV]", re.M)


def vc_extra():
    """vcgencmd do Pi 5/CM5: trilhos do PMIC (V, A → W), temperatura do PMIC e do SoC, tensões."""
    res = dict(rails=None, ext5v=None, pmic_t=None, soc_t=None, volts={})
    out = vcgencmd("pmic_read_adc")
    if out:
        rails = {}
        for name, kind, val, in PMIC_RE.findall(out):
            rails.setdefault(name, {})[kind] = float(val)
        lst = []
        for n, r in rails.items():
            if n == "EXT5V":
                res["ext5v"] = r.get("V")
                continue
            if "A" in r:
                lst.append((n, r.get("V"), r["A"], r["A"] * r["V"] if "V" in r else None))
        res["rails"] = sorted(lst, key=lambda x: -(x[3] or 0))
    for k, key in (("pmic", "pmic_t"), ("", "soc_t")):
        o = vcgencmd("measure_temp", k) if k else vcgencmd("measure_temp")
        m = re.search(r"temp=([-\d.]+)", o or "")
        if m:
            res[key] = float(m.group(1))
    for k in ("core", "sdram_c", "sdram_i", "sdram_p"):
        m = re.search(r"volt=([-\d.]+)", vcgencmd("measure_volts", k) or "")
        if m:
            res["volts"][k] = float(m.group(1))
    return res


IIO_RE = re.compile(r"^in_(voltage|current|temp|power)(\d*)(?:_(.+?))?_(raw|input)$")
IIO_UNIT = {"voltage": "V", "current": "A", "temp": "°C", "power": "W"}


def iio_channels():
    """Canais IIO (ADC do PMIC AXP, ADC do RP1…): [(dispositivo, canal, tipo, valor, unidade)]."""
    out = []
    for d in sorted(glob.glob(P("/sys/bus/iio/devices/iio:device*"))):
        dev = read_sys(d + "/name") or os.path.basename(d)
        try:
            files = set(os.listdir(d))
        except OSError:
            continue
        for f in sorted(files):
            m = IIO_RE.match(f)
            if not m:
                continue
            typ, idx, ext, kind = m.groups()
            base = f"in_{typ}{idx}" + (f"_{ext}" if ext else "")
            if kind == "raw" and base + "_input" in files:
                continue
            v = num(read_sys(os.path.join(d, f)))
            if v is None:
                continue
            if kind == "raw":
                def first(suffix, default):
                    for cand in (f"{base}_{suffix}", f"in_{typ}{idx}_{suffix}", f"in_{typ}_{suffix}"):
                        if cand in files:
                            x = num(read_sys(os.path.join(d, cand)))
                            if x is not None:
                                return x
                    return default
                v = (v + first("offset", 0.0)) * first("scale", 1.0)
            label = read_sys(os.path.join(d, base + "_label")) or ext or f"{typ}{idx}"
            out.append((dev, label, typ, v / 1000, IIO_UNIT[typ]))     # IIO: mV, mA, m°C, mW
    return out


def hwmon_other():
    """Canais elétricos do hwmon (tensão, corrente, potência, energia) e alarmes (ex.: rpi_volt subtensão)."""
    out, alarms = [], []
    unit = {"in": ("V", 1e3), "curr": ("A", 1e3), "power": ("W", 1e6), "energy": ("Wh", 3.6e9)}
    for f in sorted(glob.glob(P("/sys/class/hwmon/hwmon*/*"))):
        base = os.path.basename(f)
        d = os.path.dirname(f)
        m = re.match(r"(in|curr|power|energy)(\d+)_input$", base)
        if m:
            v = num(read_sys(f))
            if v is None:
                continue
            u, div = unit[m.group(1)]
            name = read_sys(d + "/name") or os.path.basename(d)
            label = read_sys(f"{d}/{m.group(1)}{m.group(2)}_label") or f"{m.group(1)}{m.group(2)}"
            out.append((name, label, m.group(1), v / div, u))
        elif base.endswith("_alarm"):
            v = read_sys(f)
            if v in ("0", "1"):
                alarms.append((read_sys(d + "/name") or os.path.basename(d), base[:-6], v == "1"))
    return out, alarms


def thermal_zones():
    """[(tipo, °C, [(tipo_trip, °C)])] de todas as zonas térmicas."""
    out = []
    for z in sorted(glob.glob(P("/sys/class/thermal/thermal_zone*")), key=lambda s: int(re.sub(r"\D", "", s) or 0)):
        t = num(read_sys(z + "/temp"))
        if t is None:
            continue
        trips = []
        for k in range(8):
            tt = num(read_sys(f"{z}/trip_point_{k}_temp"))
            if tt is None:
                break
            trips.append((read_sys(f"{z}/trip_point_{k}_type"), tt / 1000))
        out.append((read_sys(z + "/type") or os.path.basename(z), t / 1000, trips))
    return out


def all_temps(zones, hw, iio, bat_t, vc):
    """Todas as temperaturas: [(chave, rótulo, °C, nota)]. Tira o hwmon que repete uma zona térmica."""
    out = []
    zt = {}
    for typ, t, trips in zones:
        tr = next((tt for k, tt in trips if k in ("passive", "hot")), None) or next((tt for _k, tt in trips), None)
        out.append((f"zone:{typ}", f"{typ} (zone)", t, f"trip {tr:.0f}" if tr else ""))
        zt[typ.replace("-", "_")] = t
    for name, label, t in hw:
        if not label and name.replace("-", "_") in zt and abs(zt[name.replace("-", "_")] - t) < 0.6:
            continue
        out.append((f"hwmon:{name}:{label}", f"{name} {label}".strip(), t, ""))
    for dev, label, typ, v, _u2 in iio:
        if typ == "temp":
            out.append((f"iio:{dev}:{label}", f"{dev} {label}", v, "iio"))
    if bat_t is not None:
        out.append(("bat", "battery", bat_t, "pack"))
    if vc.get("pmic_t") is not None:
        out.append(("pmic", "PMIC (vcgencmd)", vc["pmic_t"], ""))
    if vc.get("soc_t") is not None and not zt:
        out.append(("soc", "SoC (vcgencmd)", vc["soc_t"], ""))
    return out


class TempStats:
    """Mínimo, máximo e sparkline de cada sensor durante a sessão."""

    def __init__(self, n=12):
        self.n = n
        self.d = {}

    def add(self, temps):
        for key, _lab, t, _n in temps:
            if t is None:
                continue
            s = self.d.setdefault(key, [t, t, collections.deque(maxlen=self.n)])
            s[0], s[1] = min(s[0], t), max(s[1], t)
            s[2].append(t)


class Session:
    """Contabilidade de energia desde que o monitor abriu."""

    def __init__(self):
        self.t0 = self.last = None
        self.wh_out = self.wh_in = self.mah = self.sum_w = self.secs = 0.0
        self.peak = self.low = None
        self.caps = collections.deque()

    def add(self, now, w, amps, stat, cap):
        if self.t0 is None:
            self.t0 = now
        if self.last is not None and w is not None:
            dt = min(10.0, now - self.last)
            e = abs(w) * dt / 3600
            if stat == "Charging":
                self.wh_in += e
            else:
                self.wh_out += e
            if amps is not None:
                self.mah += abs(amps) * dt / 3.6
            self.sum_w += abs(w) * dt
            self.secs += dt
        if w is not None:
            self.peak = abs(w) if self.peak is None else max(self.peak, abs(w))
            self.low = abs(w) if self.low is None else min(self.low, abs(w))
        self.last = now
        if cap is not None:
            self.caps.append((now, cap, stat))
            while self.caps and self.caps[0][0] < now - 1800:
                self.caps.popleft()

    def view(self):
        drain = None
        if len(self.caps) >= 2:
            (t0, c0, _), (t1, c1, _) = self.caps[0], self.caps[-1]
            if t1 - t0 >= 120 and c0 != c1:
                drain = (c0 - c1) / ((t1 - t0) / 3600)          # %/h (positivo = descarregando)
        return dict(dur=(self.last - self.t0) if self.t0 else 0, wh_out=self.wh_out, wh_in=self.wh_in,
                    mah=self.mah, avg=self.sum_w / self.secs if self.secs else None, peak=self.peak, low=self.low,
                    drain=drain)


POWER_HEADER = ("timestamp,epoch,bat_status,bat_capacity_pct,bat_voltage_v,bat_ocv_v,bat_current_a,bat_current_avg_a,"
                "bat_power_w,bat_temp_c,bat_cycles,bat_health_driver,bat_now,bat_full,bat_design,bat_wear_pct,"
                "bat_charge_current_a,bat_charge_voltage_v,bat_input_limit_a,bat_time_to_empty_min,"
                "bat_time_to_full_min,input_supplies,input_power_w,pmic_rails_w,pmic_ext5v_v,pmic_core_v,"
                "pmic_core_a,pmic_rails,vc_volts,session_min,session_wh_out,session_wh_in,session_mah,"
                "session_avg_w,session_peak_w,drain_pct_per_h,all_temperatures,hwmon_electrical,iio_channels,"
                "hwmon_alarms")


def g(v, fmt="{:.3f}"):
    return "" if v is None else fmt.format(v)


# ───────────────────────────── coleta ─────────────────────────────

class Collector:
    def __init__(self, a):
        self.a = a
        self.cpu = CpuStat()
        self.fan = Fan()
        self.trend_cpu = Trend()
        self.trend_rp1 = Trend()
        self.rp1_spark = collections.deque(maxlen=a.spark_len)
        self.cpu_spark = collections.deque(maxlen=a.spark_len)
        self.smart = Background(smart_read, a.smart_interval, dict(SMART_NA, health="collecting..."))
        self.aio = Background(lambda: aiov2_read(a.aiov2_timeout), a.aiov2_interval, dict(AIO_NA))
        self.vc = Background(vc_extra, 2, dict(rails=None, ext5v=None, pmic_t=None, soc_t=None, volts={}))
        self.sess = Session()
        self.tstats = TempStats(a.spark_len)
        self.slow_t = 0.0
        self.slow = {}
        self.cpu.sample()

    def start(self):
        self.smart.start()
        self.aio.start()
        self.vc.start()

    def extras(self, now, bat, hw):
        """Energia completa e todos os sensores (página 2, CSV de energia)."""
        ps = power_supplies()
        ba = next((x["a"] for x in ps if x["type"] == "Battery"), {})
        inputs = input_list(ps)
        in_w = sum(i["w"] for i in inputs if i["w"] and i["online"] == "1") if inputs else None
        amps = _u(ba, "current_now")
        self.sess.add(now, bat["w"], amps, bat["stat"], bat["pct"])
        vc = self.vc.value
        temps = all_temps(self.slow.get("zones", []), hw, self.slow.get("iio", []), _u(ba, "temp", 10), vc)
        self.tstats.add(temps)
        return dict(ba=ba, bdet=bat_detail(ba), inputs=inputs, in_w=in_w, sess=self.sess.view(), vc=vc,
                    temps=temps, bat_t=_u(ba, "temp", 10))

    def sample(self):
        now = time.time()
        cpu_pct, cores = self.cpu.sample()
        la = (read_sys("/proc/loadavg").split() + ["0", "0", "0"])[:3]
        hw = hwmon_temps()
        t_cpu = temp_cpu()
        t_gpu, gnote = temp_gpu(t_cpu, hw)
        sens = sensors_list(hw)
        rp1 = next((v for n, v, _s in sens if n == "rp1_adc"), None)
        if now - self.slow_t >= 2 or not self.slow:          # vcgencmd: 3 processos — a cada 2 s basta
            th, flags = throttle_info()
            hwo, alarms = hwmon_other()
            self.slow = dict(throt=th, flags=flags, gpu=gpu_clocks(), pcie=pcie_lines(), dec=radio_decoders(),
                             iio=iio_channels(), hwo=hwo, alarms=alarms, zones=thermal_zones())
            self.slow_t = now
        ram = ram_info()
        bat = battery_info()
        fan = self.fan.sample(now)
        trend = self.trend_cpu.add(t_cpu, now)
        rp1_tr = self.trend_rp1.add(rp1, now) if rp1 is not None else self.trend_rp1.text
        if rp1 is not None:
            self.rp1_spark.append(rp1)
        if t_cpu is not None:
            self.cpu_spark.append(t_cpu)
        scr = screen_info()
        return dict(now=now, cpu=cpu_pct, cores=cores, load=la, ncores=os.cpu_count() or len(cores) or 1,
                    freq=cpu_freq(), gov=cpu_governor(), ram=ram, t_cpu=t_cpu, t_gpu=t_gpu, gnote=gnote,
                    t_nvme=temp_nvme(hw), radio=radio_temp_summary(hw), trend=trend, rp1=rp1, rp1_trend=rp1_tr,
                    sens=sens, bat=bat, fan=fan, rpm=fan_rpm(), smart=self.smart.value, smart_t=self.smart.updated,
                    aio=self.aio.value, scr=scr, uptime=fmt_uptime(), **self.slow, **self.extras(now, bat, hw))


class DemoCollector(Collector):
    """Dados simulados (--demo): uConsole esquentando com carga, bateria descarregando, fan acompanhando."""

    def __init__(self, a):
        super().__init__(a)
        self.t0 = time.time()
        self.rng = random.Random(7)
        self.smart.fn = lambda: dict(dev="/dev/nvme0", health="PASSED", temp="44", used="3", spare="100/10",
                                     read="1.84 TB", written="912 GB", hours="1287", unsafe="23", media="0",
                                     log="0", crit="0x00")
        self.aio.fn = lambda: dict(gps="ON", lora="OFF", sdr="ON", usb="ON", power=f"{1.1 + self.rng.random() * .4:.2f}W",
                                   raw="GPS:ON LORA:OFF SDR:ON USB:ON 1.31W")
        self.vc.fn = self._demo_vc

    def _demo_vc(self):
        r = self.rng
        core_a = 0.55 + r.random() * 0.9
        rails = [("VDD_CORE", 0.72, core_a, 0.72 * core_a), ("0V8_SYS", 0.80, 0.24, 0.192),
                 ("1V8_SYS", 1.80, 0.171, 0.308), ("3V3_SYS", 3.31, 0.061, 0.201), ("1V1_SYS", 1.10, 0.134, 0.147),
                 ("3V7_WL_SW", 3.71, 0.108, 0.401), ("DDR_VDD2", 1.10, 0.021, 0.023), ("HDMI", 5.08, 0.015, 0.078),
                 ("0V8_AON", 0.80, 0.0044, 0.0035), ("3V3_DAC", 3.31, 0.0004, 0.0014), ("3V3_ADC", 3.31, 0.0005, 0.0015)]
        return dict(rails=sorted(rails, key=lambda x: -x[3]), ext5v=5.11, pmic_t=46.5 + r.random(), soc_t=None,
                    volts=dict(core=0.7195, sdram_c=0.6, sdram_i=0.6, sdram_p=1.1))

    def _demo_extras(self, now, w, cap, t_cpu, rp1):
        r = self.rng
        amps = w / 3.92
        ba = dict(status="Discharging", capacity=f"{cap:.0f}", capacity_level="Normal", health="Good", technology="Li-ion",
                  manufacturer="ClockworkPi", model_name="18650 x2", voltage_now="3920000", voltage_ocv="4010000",
                  voltage_min_design="3300000", voltage_max_design="4200000", current_now=str(int(-amps * 1e6)),
                  constant_charge_current="1200000", constant_charge_current_max="1800000",
                  constant_charge_voltage="4200000", charge_now=str(int(cap / 100 * 5.66e6)), charge_full="5660000",
                  charge_full_design="6000000", temp=str(int(305 + 20 * math.sin((now - self.t0) / 70))),
                  cycle_count="37")
        inputs = [dict(name="axp20x-usb", type="USB", online="0", v=0.0, i=0.0, w=0.0, imax=1.5, ilim=1.5, usb="SDP"),
                  dict(name="axp20x-ac", type="Mains", online="0", v=None, i=None, w=None, imax=None, ilim=None, usb="")]
        self.sess.add(now, w, amps, "Discharging", cap)
        vc = self.vc.value
        zones = [("cpu-thermal", t_cpu, [("passive", 85.0), ("critical", 110.0)])]
        hw = [("cpu_thermal", "", t_cpu), ("rp1_adc", "", rp1), ("nvme", "Composite", 41.9), ("nvme", "Sensor 1", 44.8),
              ("nvme", "Sensor 2", 39.1), ("rtl2832u", "", 38.2), ("mt7921_phy0", "", 47.0 + r.random())]
        iio = [("axp20x_adc", "pmic_temp", "temp", 44.0 + r.random(), "°C"),
               ("axp20x_adc", "batt_v", "voltage", 3.92, "V"), ("axp20x_adc", "batt_dischrg_i", "current", amps, "A"),
               ("axp20x_adc", "vbus_v", "voltage", 0.0, "V")]
        temps = all_temps(zones, hw, iio, int(ba["temp"]) / 10, vc)
        self.tstats.add(temps)
        hwo = [("rpi_volt", "in0", "in", 5.08, "V"), ("ina219", "shunt", "curr", amps * 1.1, "A")]
        self.slow.update(iio=iio, hwo=hwo, alarms=[("rpi_volt", "in0_lcrit", False)], zones=zones)
        return dict(ba=ba, bdet=bat_detail(ba), inputs=inputs, in_w=0.0, sess=self.sess.view(), vc=vc, temps=temps,
                    bat_t=int(ba["temp"]) / 10, iio=iio, hwo=hwo, alarms=[("rpi_volt", "in0_lcrit", False)], zones=zones)

    def sample(self):
        now = time.time()
        k = now - self.t0
        r = self.rng
        load = 0.5 + 0.45 * math.sin(k / 23) + 0.2 * math.sin(k / 3.1)
        cores = [clamp(load + r.uniform(-.25, .25)) * 100 for _ in range(4)]
        cpu = sum(cores) / 4
        t_cpu = 47 + 9 * math.sin(k / 40) + cpu / 25 + r.uniform(-.4, .4)
        rp1 = 43 + 4 * math.sin(k / 55) + r.uniform(-.2, .2)
        fanp = clamp((t_cpu - 45) / 15) * 100
        self.fan.on_s += 1 if fanp > 0 else 0
        self.fan.tot_s += 1
        w = 3.6 + cpu / 40 + r.uniform(-.2, .2)
        cap = max(5, 78 - k / 60)
        sens = [("cpu_thermal", t_cpu, status_temp_short(t_cpu)), ("rp1_adc", rp1, status_temp_short(rp1)),
                ("nvme", 41.9, status_temp_short(41.9)), ("rtl2832u", 38.2, status_temp_short(38.2))]
        trend = self.trend_cpu.add(t_cpu, now)
        rtr = self.trend_rp1.add(rp1, now)
        self.rp1_spark.append(rp1)
        self.cpu_spark.append(t_cpu)
        flags = [("soft temp limit", "since boot")] if k > 20 else []
        return dict(now=now, cpu=cpu, cores=cores, load=[f"{load * 3:.2f}", f"{load * 2.6:.2f}", "1.48"], ncores=4,
                    freq=int(1500 + cpu * 9), gov="ondemand", ram=(41.0 + 3 * math.sin(k / 30), 3.3, 7.9),
                    t_cpu=t_cpu, t_gpu=t_cpu, gnote="*", t_nvme=41.9, radio="rtl2832u 38.2C", trend=trend, rp1=rp1,
                    rp1_trend=rtr, sens=sens,
                    bat=dict(cap=f"{cap:.0f}", name="axp20x-battery", src="BAT", stat="Discharging", volt="3.92",
                             curr=f"{-w / 3.92:.2f}", pwr=f"{w:.2f}", eng=f"{cap / 100 * 22.2:.2f}/22.20Wh",
                             health="OK 94%", soc=status_soc_short(cap), pct=cap, w=w, hours=cap / 100 * 22.2 / w),
                    fan=dict(pct=f"{fanp:.0f}", dev="cooling_device0", type="pwm-fan", pwm=f"{int(fanp * 2.55)}/255",
                             stat="on" if fanp > 0 else "off", time=fmt_seconds(self.fan.on_s),
                             duty=f"{self.fan.on_s / self.fan.tot_s * 100:.0f}"),
                    rpm="N/A", smart=self.smart.value, smart_t=self.smart.updated, aio=self.aio.value,
                    scr=("ON", "180", "255"), uptime=fmt_uptime(),
                    throt="0x80000 CHECK" if flags else "0x0 OK", flags=flags, gpu="V3D 960MHz CORE 910MHz",
                    pcie=["0000:01:00.0 8.0 GT/s PCIe x1", "0002:01:00.0 5.0 GT/s PCIe x4"],
                    dec="dsd-fme,mmdvm_monitor", **self._demo_extras(now, w, cap, t_cpu, rp1))


# ───────────────────────────── registro CSV ─────────────────────────────

class Logger:
    def __init__(self, a):
        self.a = a
        self.enabled = a.log
        self.last = 0.0
        self.error = ""

    def force(self):
        self.last = 0.0

    def write_power(self, d):
        """power_report.log: tudo de energia e todos os sensores (o CSV principal fica igual ao v3.7)."""
        ba, vc, se = d["ba"], d["vc"], d["sess"]
        kind = "energy" if ba.get("energy_now") or ba.get("energy_full") else "charge"
        nowv, full, des = _u(ba, f"{kind}_now"), _u(ba, f"{kind}_full"), _u(ba, f"{kind}_full_design")
        unit = "Wh" if kind == "energy" else "Ah"
        core = next((r for r in (vc.get("rails") or []) if r[0] == "VDD_CORE"), None)
        tte, ttf = num(ba.get("time_to_empty_now")), num(ba.get("time_to_full_now"))
        row = [time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(d["now"])), str(int(d["now"])),
               ba.get("status", ""), ba.get("capacity", ""), g(_u(ba, "voltage_now")), g(_u(ba, "voltage_ocv")),
               g(_u(ba, "current_now")), g(_u(ba, "current_avg")), g(d["bat"]["w"], "{:.2f}"), g(d["bat_t"], "{:.1f}"),
               ba.get("cycle_count", ""), ba.get("health", ""), g(nowv, "{:.3f}" + unit), g(full, "{:.3f}" + unit),
               g(des, "{:.3f}" + unit), g(max(0.0, 100 - full / des * 100) if full and des else None, "{:.1f}"),
               g(_u(ba, "constant_charge_current"), "{:.2f}"), g(_u(ba, "constant_charge_voltage"), "{:.2f}"),
               g(_u(ba, "input_current_limit"), "{:.2f}"), g(tte / 60 if tte else None, "{:.0f}"),
               g(ttf / 60 if ttf else None, "{:.0f}"),
               ";".join(f"{i['name']}:{i['type']}:{i['online']}:{g(i['v'], '{:.2f}')}V:{g(i['i'], '{:.3f}')}A"
                        for i in d["inputs"]), g(d["in_w"], "{:.2f}"),
               g(sum(r[3] or 0 for r in vc["rails"]) if vc.get("rails") else None), g(vc.get("ext5v")),
               g(core[1] if core else None, "{:.4f}"), g(core[2] if core else None, "{:.4f}"),
               ";".join(f"{n}={g(v, '{:.3f}')}V/{g(a_, '{:.4f}')}A" for n, v, a_, _w in (vc.get("rails") or [])),
               ";".join(f"{k}={v:.4f}" for k, v in vc.get("volts", {}).items()),
               f"{se['dur'] / 60:.1f}", f"{se['wh_out']:.4f}", f"{se['wh_in']:.4f}", f"{se['mah']:.1f}",
               g(se["avg"], "{:.2f}"), g(se["peak"], "{:.2f}"), g(se["drain"], "{:.2f}"),
               ";".join(f"{lab}={t:.1f}" for _k, lab, t, _n in d["temps"]),
               ";".join(f"{n} {lab}={v:.3f}{u}" for n, lab, _t, v, u in d.get("hwo", [])),
               ";".join(f"{dev} {lab}={v:.3f}{u}" for dev, lab, _t, v, u in d.get("iio", [])),
               ";".join(f"{n} {lab}={'ALARM' if on else 'ok'}" for n, lab, on in d.get("alarms", []))]
        try:
            new = not os.path.exists(self.a.power_log) or os.path.getsize(self.a.power_log) == 0
            buf = io.StringIO()
            csv.writer(buf, quoting=csv.QUOTE_ALL, lineterminator="\n").writerow(row)
            with open(self.a.power_log, "a", encoding="utf-8") as fh:
                if new:
                    fh.write(POWER_HEADER + "\n")
                fh.write(buf.getvalue())
            if new:
                give_back(self.a.power_log)
        except OSError as exc:
            self.error = str(exc)

    def write(self, d, peltier):
        if not self.enabled or d["now"] - self.last < self.a.log_interval:
            return
        self.last = d["now"]
        b, f, s, ai = d["bat"], d["fan"], d["smart"], d["aio"]
        row = [time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(d["now"])), str(int(d["now"])), d["uptime"],
               f"{d['cpu']:.0f}", *d["load"], str(d["ncores"]), str(d["freq"] or "N/A"), d["gov"],
               f"{d['ram'][0]:.0f}", f"{d['ram'][1]:.1f}", f"{d['ram'][2]:.1f}", f1(d["t_cpu"]), f1(d["t_gpu"]),
               d["gnote"], f1(d["t_nvme"]), d["radio"], d["trend"], d["throt"], d["gpu"],
               b["cap"], b["name"], b["src"], b["stat"], b["volt"], b["curr"], b["pwr"], b["eng"], b["health"], b["soc"],
               f["pct"], f["dev"], f["type"], f["pwm"], f["stat"], f["time"], f["duty"],
               ai["gps"], ai["lora"], ai["sdr"], ai["usb"], ai["power"], ai["raw"],
               s["dev"], s["health"], s["temp"], s["used"], s["spare"], s["read"], s["written"], s["hours"],
               s["unsafe"], s["media"], s["log"], s["crit"],
               ";".join(f"{n:<14} {v:5.1f} C {st}" for n, v, st in d["sens"]) or "N/A", ";".join(d["pcie"]),
               *d["scr"], d["dec"], "1" if b["stat"] == "Charging" else "0", d["rpm"], d["rp1_trend"], peltier]
        try:
            new = not os.path.exists(self.a.log_file) or os.path.getsize(self.a.log_file) == 0
            buf = io.StringIO()
            w = csv.writer(buf, quoting=csv.QUOTE_ALL, lineterminator="\n")
            w.writerow(row)
            with open(self.a.log_file, "a", encoding="utf-8") as fh:
                if new:
                    fh.write(CSV_HEADER + "\n")
                fh.write(buf.getvalue())
            if new:
                give_back(self.a.log_file)
            self.error = ""
        except OSError as exc:
            self.error = str(exc)
        if self.a.power_log:
            self.write_power(d)


# ───────────────────────────── tela ─────────────────────────────

BR_L = (0x40, 0x04, 0x02, 0x01)
BR_R = (0x80, 0x20, 0x10, 0x08)


class UI:
    GRAD = {"cpu": [28, 34, 70, 106, 142, 178, 214, 208, 202, 196],
            "heat": [33, 39, 45, 49, 85, 135, 171, 208, 202, 196],
            "power": [24, 25, 31, 32, 38, 44, 45, 51, 87, 159],
            "fan": [58, 64, 100, 136, 172, 178, 214, 220, 226, 229],
            "good": [196, 202, 208, 214, 178, 142, 106, 70, 34, 28]}

    def __init__(self, scr, a):
        self.scr = scr
        self.a = a
        self.ascii = a.ascii
        self.color = curses.has_colors() and not a.no_color
        self.c, self.grad = {}, {}
        self._colors()
        self.B = dict(tl="+", tr="+", bl="+", br="+", h="-", v="|", lt="[", rt="]") if self.ascii else \
            dict(tl="╭", tr="╮", bl="╰", br="╯", h="─", v="│", lt="┤", rt="├")
        self.hist = {k: collections.deque(maxlen=1200) for k in ("cpu", "temp", "rp1", "w", "fan")}
        self.blink = 0
        self.page = 1

    def _colors(self):
        names = dict(green=114, yellow=221, red=203, cyan=80, magenta=176, blue=75, white=252, dim=242, border=66,
                     title=231, hi=117, purple=135, orange=208, coldblue=33)
        basic = dict(green=curses.COLOR_GREEN, yellow=curses.COLOR_YELLOW, red=curses.COLOR_RED,
                     cyan=curses.COLOR_CYAN, magenta=curses.COLOR_MAGENTA, blue=curses.COLOR_BLUE,
                     white=curses.COLOR_WHITE, dim=curses.COLOR_WHITE, border=curses.COLOR_CYAN,
                     title=curses.COLOR_WHITE, hi=curses.COLOR_CYAN, purple=curses.COLOR_MAGENTA,
                     orange=curses.COLOR_YELLOW, coldblue=curses.COLOR_BLUE)
        if not self.color:
            for n in names:
                self.c[n] = curses.A_DIM if n in ("dim", "border") else curses.A_NORMAL
            self.c["title"] = self.c["hi"] = curses.A_BOLD
            self.grad = {g: [curses.A_NORMAL] * 10 for g in self.GRAD}
            return
        curses.start_color()
        try:
            curses.use_default_colors()
            bg = -1
        except curses.error:
            bg = curses.COLOR_BLACK
        rich = curses.COLORS >= 256
        pair = 1
        for n, col in names.items():
            curses.init_pair(pair, col if rich else basic[n], bg)
            self.c[n] = curses.color_pair(pair) | (curses.A_BOLD if n == "title" else 0) | \
                (curses.A_DIM if n == "dim" and not rich else 0)
            pair += 1
        for g, cols in self.GRAD.items():
            lst = []
            for i, col in enumerate(cols):
                if not rich:
                    col = [curses.COLOR_GREEN, curses.COLOR_YELLOW, curses.COLOR_RED][min(2, i * 3 // 10)]
                curses.init_pair(pair, col, bg)
                lst.append(curses.color_pair(pair))
                pair += 1
            self.grad[g] = lst

    def ga(self, g, frac):
        lst = self.grad[g]
        return lst[min(len(lst) - 1, max(0, int(frac * len(lst))))]

    def status_attr(self, s):
        s = str(s)
        if s.startswith("OK") or s in ("PASSED", "stable"):
            return self.c["green"]
        if s.startswith(("ATT", "WARN", "CHECK")) or "CHECK" in s:
            return self.c["yellow"]
        if s.startswith(("BAD", "CRIT", "FAIL")):
            return self.c["red"]
        return self.c["cyan"]

    # ---------- primitivas ----------
    def put(self, y, x, s, attr=0):
        h, w = self.scr.getmaxyx()
        if y < 0 or y >= h or x >= w or x < 0:
            return x
        s = s[: max(0, w - x - (1 if y == h - 1 else 0))]
        if s:
            try:
                self.scr.addstr(y, x, s, attr)
            except curses.error:
                pass
        return x + len(s)

    def seq(self, y, x, parts, maxw=None):
        """Escreve [(texto, atributo)] em sequência; corta em maxw."""
        end = x + maxw if maxw else 10_000
        for txt, at in parts:
            if x >= end:
                break
            x = self.put(y, x, txt[: end - x], at)
        return x

    def box(self, y, x, h, w, title, extra="", tcol="title"):
        if h < 2 or w < 6:
            return
        B, a = self.B, self.c["border"]
        self.put(y, x, B["tl"] + B["h"] * (w - 2) + B["tr"], a)
        for i in range(1, h - 1):
            self.put(y + i, x, B["v"], a)
            self.put(y + i, x + w - 1, B["v"], a)
        self.put(y + h - 1, x, B["bl"] + B["h"] * (w - 2) + B["br"], a)
        self.put(y, x + 2, B["lt"], a)
        self.put(y, x + 3, f" {title} ", self.c[tcol] | curses.A_BOLD)
        self.put(y, x + 5 + len(title), B["rt"], a)
        if extra:
            ex = f" {extra} "
            xx = x + w - 3 - len(ex)
            if xx > x + 8 + len(title):
                self.put(y, xx, B["lt"], a)
                self.put(y, xx + 1, ex, self.c["dim"])
                self.put(y, xx + 1 + len(ex), B["rt"], a)

    def graph(self, y, x, h, w, values, lo, hi, grad):
        """Área em braille (2×4 pontos por célula), escala lo..hi."""
        if h <= 0 or w <= 0:
            return
        n = w if self.ascii else 2 * w
        vals = list(values)[-n:]
        vals = [None] * (n - len(vals)) + vals
        dots = h * (1 if self.ascii else 4)
        fills = []
        for v in vals:
            if v is None:
                fills.append(0)
                continue
            f = clamp((v - lo) / (hi - lo) if hi > lo else 0)
            k = int(round(f * dots))
            fills.append(max(1, k) if f > 0.004 else k)
        for cy in range(h):
            frac = (h - cy - 0.5) / h
            if self.ascii:
                row = h - cy
                self.put(y + cy, x, "".join("#" if k >= row else " " for k in fills), self.ga(grad, frac))
                continue
            chars = []
            for cx in range(w):
                bits = 0
                for side in (0, 1):
                    k = fills[2 * cx + side]
                    tbl = BR_L if side == 0 else BR_R
                    for r in range(4):
                        if (h - 1 - cy) * 4 + r < k:
                            bits |= tbl[r]
                chars.append(chr(0x2800 + bits) if bits else " ")
            self.put(y + cy, x, "".join(chars), self.ga(grad, frac))

    def meter(self, y, x, w, label, frac, value, grad, lw=11, vw=10, vattr=None):
        """rótulo ■■■■■■■■□□□□ valor"""
        self.put(y, x, f"{label:<{lw}}"[:lw], self.c["white"])
        bw = w - lw - vw - 1
        if bw >= 3:
            full = "#" if self.ascii else "■"
            filled = int(round(clamp(frac) * bw))
            for i in range(bw):
                if i < filled:
                    self.put(y, x + lw + i, full, self.ga(grad, i / max(1, bw - 1)))
                else:
                    self.put(y, x + lw + i, "." if self.ascii else "■", self.c["dim"] | curses.A_DIM)
            self.put(y, x + lw + bw + 1, f"{value:>{vw}}"[:vw], vattr or self.c["hi"])
        else:
            self.put(y, x + lw, str(value)[: max(0, w - lw)], vattr or self.c["hi"])

    def sq(self, v):
        on = str(v).upper() in ("ON", "1")
        off = str(v).upper() in ("OFF", "0")
        if on:
            return ("#" if self.ascii else "■", self.c["green"])
        if off:
            return ("." if self.ascii else "■", self.c["dim"])
        return (str(v), self.c["cyan"])

    def tval(self, t, unit=" °C"):
        return (f"{f1(t)}{unit if t is not None else ''}", self.c[temp_grade(t)])

    # ---------- desenho ----------
    def push(self, d):
        self.hist["cpu"].append(d["cpu"])
        self.hist["temp"].append(d["t_cpu"])
        self.hist["rp1"].append(d["rp1"])
        self.hist["w"].append(d["bat"]["w"])
        self.hist["fan"].append(num(d["fan"]["pct"]))
        self.blink += 1

    def draw(self, d, peltier, logger):
        self.scr.erase()
        H, W = self.scr.getmaxyx()
        if W < 80 or H < 24:
            self.put(0, 0, f"Terminal too small: {W}x{H} — need at least 80x24 (q to quit)", self.c["yellow"])
            self.scr.refresh()
            return
        self.header(W, d, peltier, logger)
        body = H - 2
        hA = max(10, int(body * 0.40))
        hB = max(8, int(body * 0.27))
        hC = body - hA - hB
        if hC < 8:
            hB = max(7, body - hA - 8)
            hC = body - hA - hB
        L = W // 2
        R = W - L
        y = 1
        self.p_cpu(y, 0, hA, L, d)
        self.p_temps(y, L, hA, R, d)
        y += hA
        self.p_battery(y, 0, hB, L, d)
        self.p_fan(y, L, hB, R, d, peltier)
        y += hB
        self.p_smart(y, 0, hC, L, d)
        self.p_diag(y, L, hC, R, d)
        self.footer(H - 1, W, logger)
        self.scr.refresh()

    def draw2(self, d, peltier, logger):
        """Página 2: energia completa e todos os sensores, mesma grade de painéis."""
        self.scr.erase()
        H, W = self.scr.getmaxyx()
        if W < 80 or H < 24:
            self.put(0, 0, f"Terminal too small: {W}x{H} — need at least 80x24 (q to quit)", self.c["yellow"])
            self.scr.refresh()
            return
        self.header(W, d, peltier, logger)
        body = H - 2
        hA = max(11, int(body * 0.52))
        hB = body - hA
        L = W // 2
        R = W - L
        self.p_bat_detail(1, 0, hA, L, d)
        self.p_energy(1, L, hA, R, d)
        self.p_rails(1 + hA, 0, hB, L, d)
        self.p_sensors(1 + hA, L, hB, R, d)
        self.footer(H - 1, W, logger)
        self.scr.refresh()

    def kv_grid(self, y, x, h, w, rows, lw=15):
        """Pares rótulo/valor em quantas colunas couberem."""
        if h <= 0 or not rows:
            return
        ncol = max(1, -(-len(rows) // h))
        cw = w // ncol
        for k, (lab, val) in enumerate(rows):
            cx, cy = k // h, k % h
            if cx >= ncol:
                break
            xx = x + cx * cw
            self.put(y + cy, xx, f"{lab:<{lw}}"[:lw], self.c["white"])
            self.put(y + cy, xx + lw, str(val)[: max(0, cw - lw - 1)], self.status_attr(val) if lab in (
                "Driver health",) else self.c["hi"])

    def p_bat_detail(self, y, x, h, w, d):
        ba = d["ba"]
        b = d["bat"]
        self.box(y, x, h, w, "◢ BATTERY DETAIL" if not self.ascii else "BATTERY DETAIL",
                 f"{b['name'] or 'no battery'} · {ba.get('technology', '?')}", "yellow")
        ix, iw = x + 2, w - 4
        if not ba:
            self.put(y + 1, ix, "no battery found in /sys/class/power_supply", self.c["dim"])
            return
        self.meter(y + 1, ix, iw, "Capacity", (b["pct"] or 0) / 100, f"{b['cap']}% {b['soc']}", "good",
                   vw=14, vattr=self.status_attr(b["soc"]))
        self.kv_grid(y + 2, ix, h - 3, iw, d["bdet"])

    def p_energy(self, y, x, h, w, d):
        se = d["sess"]
        dur = fmt_seconds(se["dur"]).replace("min", "m")
        self.box(y, x, h, w, "⚡ ENERGY / INPUT" if not self.ascii else "ENERGY / INPUT", f"session {dur}", "green")
        ix, iw = x + 2, w - 4
        b, vc = d["bat"], d["vc"]
        rails = vc.get("rails")
        rw = sum(r[3] or 0 for r in rails) if rails else None
        r = y + 1
        line = [("Battery ", self.c["white"]), (f"{g(b['w'], '{:.2f}') or 'N/A'} W", self.c["yellow"]),
                (f" {b['stat']}", self.c["dim"])]
        if d["in_w"] is not None:
            line += [("   Input ", self.c["white"]), (f"{d['in_w']:.2f} W", self.c["green"])]
        if rw is not None:
            line += [("   CM5 rails ", self.c["white"]), (f"{rw:.2f} W", self.c["hi"])]
        rows = [line]
        rows.append([("Session ", self.c["white"]), (f"{se['wh_out']:.3f} Wh out", self.c["yellow"]),
                     (f"   {se['wh_in']:.3f} Wh in", self.c["green"]), (f"   {se['mah']:.0f} mAh", self.c["hi"])])
        if se["avg"] is not None:
            rows.append([("Power   ", self.c["white"]), ("avg ", self.c["dim"]), (f"{se['avg']:.2f} W", self.c["hi"]),
                         ("   min ", self.c["dim"]), (f"{se['low']:.2f} W", self.c["hi"]),
                         ("   peak ", self.c["dim"]), (f"{se['peak']:.2f} W", self.c["yellow"])])
        if se["drain"] is not None:
            dr = se["drain"]
            ln = [("Drain   ", self.c["white"]), (f"{dr:+.1f} %/h", self.c["yellow"] if dr > 0 else self.c["green"])]
            if dr > 0.1 and b["pct"]:
                ln += [(f"   ≈ {fmt_hours(b['pct'] / dr)} to empty at this rate", self.c["dim"])]
            rows.append(ln)
        else:
            rows.append([("Drain   ", self.c["white"]), ("measuring (needs 2 min and a 1% change)", self.c["dim"])])
        for i in d["inputs"]:
            on = i["online"] == "1"
            ln = [(f"{i['name'][:14]:<15}", self.c["white"]), self.sq("ON" if on else "OFF"),
                  (f" {i['type']}{(' ' + i['usb']) if i['usb'] else ''}", self.c["dim"])]
            if i["v"] is not None:
                ln += [(f"  {i['v']:.2f} V", self.c["hi"])]
            if i["i"] is not None:
                ln += [(f"  {i['i']:.2f} A", self.c["hi"])]
            if i["w"]:
                ln += [(f"  {i['w']:.2f} W", self.c["green"])]
            lim = i["ilim"] or i["imax"]
            if lim:
                ln += [(f"  limit {lim:.2f} A", self.c["dim"])]
            rows.append(ln)
        for ln in rows:
            if r >= y + h - 3:
                break
            self.seq(r, ix, ln, iw)
            r += 1
        gh = y + h - 1 - r
        if gh >= 2:
            ws = [v for v in self.hist["w"] if v is not None]
            hi = max(5.0, (max(ws) if ws else 5) * 1.15)
            self.graph(r, ix, gh, iw, self.hist["w"], 0, hi, "power")
            lab = f"battery W 0–{hi:.0f}" if not self.ascii else f"battery W 0-{hi:.0f}"
            self.put(r, ix + iw - len(lab), lab, self.c["dim"])

    def p_rails(self, y, x, h, w, d):
        vc = d["vc"]
        rails = vc.get("rails")
        tot = sum(r[3] or 0 for r in rails) if rails else None
        extra = (f"total {tot:.2f} W" + (f" · EXT5V {vc['ext5v']:.2f} V" if vc.get("ext5v") else "")) if rails else ""
        self.box(y, x, h, w, "▣ PMIC RAILS / ELECTRICAL" if not self.ascii else "PMIC RAILS / ELECTRICAL", extra, "blue")
        ix, iw = x + 2, w - 4
        r = y + 1
        end = y + h - 1
        if rails:
            mx = max((x_[3] or 0) for x_ in rails) or 1
            for name, v, a_, w_ in rails:
                if r >= end:
                    break
                txt = f"{name[:11]:<11} {g(v, '{:.3f}') or '  -  ':>6} V {a_:7.4f} A {g(w_, '{:.3f}') or '-':>6} W "
                self.put(r, ix, txt[:iw], self.c["white"])
                bw = iw - len(txt)
                if bw > 2 and w_:
                    n = max(1, int(round(w_ / mx * bw)))
                    self.put(r, ix + len(txt), ("#" if self.ascii else "▪") * n, self.ga("cpu", w_ / mx))
                r += 1
        else:
            self.put(r, ix, "vcgencmd pmic_read_adc not available (Pi 5 / CM5 firmware)", self.c["dim"])
            r += 1
        vs = vc.get("volts") or {}
        if vs and r < end:
            self.seq(r, ix, [("volts  ", self.c["white"])] + [(f"{k} {v:.3f}  ", self.c["hi"]) for k, v in vs.items()], iw)
            r += 1
        for dev, lab, typ, v, u in d.get("iio", []):
            if typ == "temp" or r >= end:
                continue
            self.seq(r, ix, [(f"{(dev + ' ' + lab)[:26]:<27}", self.c["dim"]), (f"{v:.3f} {u}", self.c["hi"])], iw)
            r += 1
        for name, lab, _t, v, u in d.get("hwo", []):
            if r >= end:
                break
            self.seq(r, ix, [(f"{(name + ' ' + lab)[:26]:<27}", self.c["dim"]), (f"{v:.3f} {u}", self.c["hi"])], iw)
            r += 1
        for name, lab, on in d.get("alarms", []):
            if r >= end:
                break
            self.seq(r, ix, [(f"{(name + ' ' + lab)[:26]:<27}", self.c["dim"]),
                             ("ALARM" if on else "ok", self.c["red"] if on else self.c["green"])], iw)
            r += 1

    def p_sensors(self, y, x, h, w, d):
        temps = d["temps"]
        rows = h - 2
        self.box(y, x, h, w, "◆ ALL SENSORS" if not self.ascii else "ALL SENSORS",
                 f"{len(temps)} sensors · min/max since start" + (f" · +{len(temps) - rows} more" if len(temps) > rows else ""),
                 "orange")
        ix, iw = x + 2, w - 4
        st = self.tstats.d if hasattr(self, "tstats") else {}
        for k, (key, lab, t, note) in enumerate(temps[:rows]):
            r = y + 1 + k
            s = st.get(key)
            mn_mx = f"{s[0]:5.1f}–{s[1]:5.1f}" if s else ""
            spark = sparkline(list(s[2])) if s and not self.ascii else ""
            self.seq(r, ix, [(f"{lab[:21]:<22}", self.c["white"]), self.tval(t), (f"  {mn_mx}", self.c["dim"]),
                             (f"  {spark}", self.c[temp_grade(t)]), (f"  {note}", self.c["dim"])], iw)

    def header(self, W, d, peltier, logger):
        x = self.put(0, 0, " uCONSOLE CM5 HW MONITOR ", curses.A_REVERSE | curses.A_BOLD)
        plat = platform_short()
        x = self.seq(0, x + 1, [(plat, self.c["hi"]), (" │ ", self.c["border"]),
                                (f"up {d['uptime']}", self.c["white"]), (" │ ", self.c["border"]),
                                ("PELTIER ", self.c["white"]),
                                ("ON" if peltier == "ON" else "OFF", self.c["green"] if peltier == "ON" else self.c["dim"]),
                                (" │ ", self.c["border"])])
        if logger.enabled:
            lg = [("LOG ", self.c["white"]), (f"{self.a.log_interval:g}s {os.path.basename(self.a.log_file)}",
                                              self.c["red"] if logger.error else self.c["dim"])]
        else:
            lg = [("LOG off", self.c["dim"])]
        clock = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(d["now"]))
        if W - x < 40:
            clock = clock[11:]
        self.seq(0, x, lg, max(0, W - len(clock) - 2 - x))
        self.put(0, W - len(clock) - 1, clock, self.c["dim"])

    def footer(self, y, W, logger):
        keys = [("q", "quit"), ("Tab", f"page {self.page}/2"), ("p", "peltier"),
                ("l", "log:" + ("on" if logger.enabled else "off")), ("s", "smart now")]
        x = 1
        for k, lab in keys:
            x = self.put(y, x, k, self.c["hi"] | curses.A_BOLD)
            x = self.put(y, x + 1, lab, self.c["dim"]) + 3
        if logger.error:
            self.put(y, x, f"log error: {logger.error}"[: W - x - 1], self.c["red"])

    # CPU / SYSTEM
    def p_cpu(self, y, x, h, w, d):
        freq = f"{d['freq']} MHz" if d["freq"] else "N/A"
        self.box(y, x, h, w, "◤ CPU / SYSTEM" if not self.ascii else "CPU / SYSTEM",
                 f"{d['ncores']} cores · {freq} · {d['gov']}", "green")
        ix, iw = x + 2, w - 4
        lines = 5 if len(d["cores"]) else 4
        gh = h - 2 - lines
        if gh >= 2:
            self.graph(y + 1, ix, gh, iw, self.hist["cpu"], 0, 100, "cpu")
            self.put(y + 1, ix, f"CPU {d['cpu']:.0f}%", self.c["white"] | curses.A_BOLD)
        r = y + 1 + max(0, gh)
        self.meter(r, ix, iw, "CPU usage", d["cpu"] / 100, f"{d['cpu']:.0f}%", "cpu")
        r += 1
        if d["cores"]:
            cw = max(8, (iw - 2) // max(1, len(d["cores"])))
            xx = ix
            for i, c in enumerate(d["cores"][:8]):
                bw = cw - 8
                self.put(r, xx, f"C{i}", self.c["dim"])
                n = int(round(clamp(c / 100) * bw))
                self.put(r, xx + 3, ("#" if self.ascii else "▪") * n, self.ga("cpu", c / 100))
                self.put(r, xx + 3 + n, ("." if self.ascii else "·") * (bw - n), self.c["dim"])
                self.put(r, xx + 3 + bw, f"{c:3.0f}%", self.c["white"])
                xx += cw
            r += 1
        l1 = num(d["load"][0]) or 0
        self.meter(r, ix, iw, "Load avg", l1 / d["ncores"], " ".join(d["load"]), "cpu", vw=16)
        r += 1
        pct, used, tot = d["ram"]
        self.meter(r, ix, iw, "RAM", pct / 100, f"{pct:.0f}% {used:.1f}/{tot:.1f}G", "cpu", vw=16)
        r += 1
        self.seq(r, ix, [("GPU clocks ", self.c["white"]), (d["gpu"], self.c["hi"])], iw)

    # TEMPERATURES
    def p_temps(self, y, x, h, w, d):
        tr_attr = self.c[trend_grade(d["trend"])]
        self.box(y, x, h, w, "◆ TEMPERATURES" if not self.ascii else "TEMPERATURES", f"trend {d['trend']}", "orange")
        ix, iw = x + 2, w - 4
        rows = []
        for lab, t, extra in (("CPU", d["t_cpu"], ""), ("GPU", d["t_gpu"], "(SoC)" if d["gnote"] == "*" else ""),
                              ("NVMe", d["t_nvme"], ""), ("RP1", d["rp1"], "")):
            rows.append((lab, t, extra))
        shown = ("cpu", "rp1_adc", "nvme")
        others = [(lab, t, status_temp_short(t)) for key, lab, t, _n in d["temps"]
                  if not any(x in key for x in shown) and not key.startswith("zone:")]
        need = len(rows) + 1
        gh = h - 2 - need - min(len(others), max(0, h - 2 - need - 3))
        n_oth = max(0, h - 2 - need - max(2, gh))
        gh = h - 2 - need - n_oth
        if gh >= 2:
            self.graph(y + 1, ix, gh, iw, self.hist["temp"], 25, 85, "heat")
            self.seq(y + 1, ix, [("CPU ", self.c["white"] | curses.A_BOLD), self.tval(d["t_cpu"]),
                                 ("  RP1 ", self.c["white"]), self.tval(d["rp1"])])
            lab = "25–85 °C" if not self.ascii else "25-85 C"
            self.put(y + 1, ix + iw - len(lab), lab, self.c["dim"])
        r = y + 1 + max(0, gh)
        for lab, t, extra in rows:
            st = status_temp_short(t)
            val = f"{f1(t)}°C {st}"
            self.meter(r, ix, iw, f"{lab} {extra}".strip(), ((t or 0) - 20) / 65, val, "heat", vw=16,
                       vattr=self.status_attr(st))
            r += 1
        spark = sparkline(list(self.hist["rp1"])[-12:] if not self.ascii else [])
        self.seq(r, ix, [("RP1 trend ", self.c["white"]), (d["rp1_trend"], self.c[trend_grade(d["rp1_trend"])]),
                         ("  " + spark, self.c[temp_grade(d["rp1"])]),
                         ("   CPU trend ", self.c["white"]), (d["trend"], tr_attr)], iw)
        r += 1
        for name, t, st in others[:n_oth]:
            self.seq(r, ix, [(f"{name[:21]:<22}", self.c["dim"]), self.tval(t), (f"  {st}", self.status_attr(st))], iw)
            r += 1

    # BATTERY / POWER
    def p_battery(self, y, x, h, w, d):
        b = d["bat"]
        left = f"≈ {fmt_hours(b['hours'])} {'left' if b['stat'] == 'Discharging' else 'to full'}" \
            if b.get("hours") else b["stat"] or ""
        self.box(y, x, h, w, "◢ BATTERY / POWER" if not self.ascii else "BATTERY / POWER", left, "yellow")
        ix, iw = x + 2, w - 4
        if b["cap"] == "BAT N/A":
            self.put(y + 1, ix, "no battery found in /sys/class/power_supply", self.c["dim"])
            return
        lines = [
            [("Source  ", self.c["white"]), (f"{b['src']:<7}", self.c["hi"]), ("State  ", self.c["white"]),
             (b["stat"], self.c["green"] if b["stat"] == "Charging" else self.c["hi"])],
            [("Voltage ", self.c["white"]), (f"{b['volt']} V", self.c["hi"]), ("   Current ", self.c["white"]),
             (f"{b['curr']} A", self.c["hi"]), ("   Power ", self.c["white"]), (f"{b['pwr']} W", self.c["yellow"])],
            [("Energy  ", self.c["white"]), (b["eng"], self.c["hi"]), ("   Health ", self.c["white"]),
             (b["health"], self.status_attr(b["health"]))],
            [("SoC     ", self.c["white"]), (b["soc"], self.status_attr(b["soc"]))]
            + ([("   Temp ", self.c["white"]), self.tval(d["bat_t"])] if d["bat_t"] is not None else [])
            + ([("   Cycles ", self.c["white"]), (d["ba"]["cycle_count"], self.c["hi"])] if d["ba"].get("cycle_count")
               else [("   ", 0), (b["name"], self.c["dim"])]),
        ]
        se = d["sess"]
        if se["avg"] is not None:
            lines.append([("Session ", self.c["white"]), (f"{se['wh_out']:.2f} Wh out", self.c["yellow"])]
                         + ([("  " + f"{se['wh_in']:.2f} Wh in", self.c["green"])] if se["wh_in"] > 0.005 else [])
                         + [("  avg ", self.c["white"]), (f"{se['avg']:.2f} W", self.c["hi"]),
                            ("  peak ", self.c["white"]), (f"{se['peak']:.2f} W", self.c["hi"])])
        rails = d["vc"].get("rails")
        ins = [i for i in d["inputs"] if i["online"] == "1"]
        if ins or rails:
            ln = []
            for i in ins[:1]:
                ln += [("Input   ", self.c["white"]), (f"{i['type']} {g(i['v'], '{:.2f}')} V {g(i['i'], '{:.2f}')} A",
                                                       self.c["green"])]
            if rails:
                ln += [("   " if ln else "CM5     ", self.c["white"]),
                       (f"rails {sum(r[3] or 0 for r in rails):.2f} W", self.c["hi"])]
                if d["vc"].get("ext5v"):
                    ln += [(f" · 5V {d['vc']['ext5v']:.2f} V", self.c["dim"])]
            lines.append(ln)
        gh = h - 2 - 1 - len(lines)
        r = y + 1
        lines = lines[: max(0, h - 3)]
        self.meter(r, ix, iw, "Battery", (b["pct"] or 0) / 100, f"{b['cap']}%", "good",
                   vattr=self.status_attr(b["soc"]))
        r += 1
        for ln in lines[: h - 3]:
            self.seq(r, ix, ln, iw)
            r += 1
        if gh >= 2:
            ws = [v for v in self.hist["w"] if v is not None]
            hi = max(5.0, (max(ws) if ws else 5) * 1.15)
            self.graph(r, ix, gh, iw, self.hist["w"], 0, hi, "power")
            lab = f"W 0–{hi:.0f}" if not self.ascii else f"W 0-{hi:.0f}"
            self.put(r, ix + iw - len(lab), lab, self.c["dim"])

    # FAN / COOLING
    def p_fan(self, y, x, h, w, d, peltier):
        f = d["fan"]
        self.box(y, x, h, w, "◇ FAN / COOLING" if not self.ascii else "FAN / COOLING", f"duty {f['duty']}%", "cyan")
        ix, iw = x + 2, w - 4
        pct = num(f["pct"])
        if pct and pct > 0:
            period = max(1, 3 - int(pct * 2 / 100))
            icon = ("●" if (self.blink // period) % 2 == 0 else "○", self.c["yellow"])
        else:
            icon = ("○", self.c["dim"])
        if self.ascii:
            icon = ("*" if icon[0] == "●" else "o", icon[1])
        r = y + 1
        self.put(r, ix, icon[0], icon[1])
        rpm = f" {d['rpm']} rpm" if d["rpm"] != "N/A" else ""
        self.meter(r, ix + 2, iw - 2, "Fan", (pct or 0) / 100, f"{f['pct']}%{rpm}", "fan", lw=9, vw=12)
        r += 1
        lines = [
            [("Device  ", self.c["white"]), (f["dev"], self.c["hi"]), (f"  ({f['type']})", self.c["dim"])],
            [("PWM     ", self.c["white"]), (f["pwm"], self.c["hi"]), ("   State ", self.c["white"]), self.sq(f["stat"]),
             (f" {f['stat']}", self.c["white"]), ("   On-time ", self.c["white"]), (f["time"], self.c["hi"])],
            [("Peltier ", self.c["white"]), self.sq(peltier), (f" {peltier}", self.c["green"] if peltier == "ON"
                                                               else self.c["dim"]),
             ("   manual (key p)", self.c["dim"])],
        ]
        for ln in lines[: h - 3]:
            self.seq(r, ix, ln, iw)
            r += 1
        gh = y + h - 1 - r
        if gh >= 2:
            self.graph(r, ix, gh, iw, self.hist["fan"], 0, 100, "fan")
            self.put(r, ix + iw - 5, "fan %", self.c["dim"])

    # NVMe SMART
    def p_smart(self, y, x, h, w, d):
        s = d["smart"]
        upd = time.strftime("%H:%M:%S", time.localtime(d["smart_t"])) if d["smart_t"] else "—"
        self.box(y, x, h, w, "◇ NVMe SMART" if not self.ascii else "NVMe SMART",
                 f"every {self.a.smart_interval:g}s · {upd}", "magenta")
        ix, iw = x + 2, w - 4
        r = y + 1
        if s["dev"] == "N/A":
            self.put(r, ix, s["health"], self.c["dim"])
            self.put(r + 1, ix, "smartctl needs root: run with sudo or allow", self.c["dim"])
            self.put(r + 2, ix, "'sudo -n smartctl' (NOPASSWD) for this user", self.c["dim"])
            return
        used = num(s["used"])
        life = "N/A" if used is None else "CRIT" if used >= 100 else "BAD" if used >= 90 else "ATT" if used >= 70 else "OK"
        uns = num(s["unsafe"])
        uns_st = "ATT" if uns is not None and uns >= 50 else "OK"
        rows = [
            [("Device  ", self.c["white"]), (s["dev"], self.c["hi"]), ("   Health ", self.c["white"]),
             (s["health"], self.status_attr(s["health"]))],
            [("Temp    ", self.c["white"]), self.tval(num(s["temp"])), ("   Critical warning ", self.c["white"]),
             (s["crit"], self.c["green"] if s["crit"] in ("0x00", "0") else self.c["red"])],
            None,
            [("Spare   ", self.c["white"]), (s["spare"], self.c["hi"]), ("   Hours ", self.c["white"]),
             (f"{s['hours']} h", self.c["hi"])],
            [("Read    ", self.c["white"]), (s["read"], self.c["hi"]), ("   Written ", self.c["white"]),
             (s["written"], self.c["hi"])],
            [("Unsafe shutdowns ", self.c["white"]), (s["unsafe"], self.c["hi"]), (f" {uns_st}", self.status_attr(uns_st)),
             ("   Media errors ", self.c["white"]),
             (s["media"], self.c["green"] if s["media"] == "0" else self.c["red"]),
             ("   Log ", self.c["white"]), (s["log"], self.c["hi"])],
        ]
        for ln in rows:
            if r >= y + h - 1:
                break
            if ln is None:
                self.meter(r, ix, iw, "Endurance", (used or 0) / 100, f"{s['used']}% used {life}", "cpu", lw=10,
                           vw=15, vattr=self.status_attr(life))
            else:
                self.seq(r, ix, ln, iw)
            r += 1

    # PCIe / DIAGNOSTICS
    def p_diag(self, y, x, h, w, d):
        self.box(y, x, h, w, "▣ PCIe / DIAGNOSTICS" if not self.ascii else "PCIe / DIAGNOSTICS",
                 f"{os.uname().machine} · {os.uname().release[:18]}", "blue")
        ix, iw = x + 2, w - 4
        ai, (sc, sb, sm) = d["aio"], d["scr"]
        thr = [("Throttle ", self.c["white"]), (d["throt"], self.status_attr(d["throt"].split(" ")[-1]))]
        flags = []
        for name, when in d["flags"]:
            flags.append((("  " if flags else "  ") + f"{name} ({when})",
                          self.c["red"] if when == "now" else self.c["yellow"]))
        pw = num((ai["power"] or "").rstrip("W"))
        aio = [("AIO  GPS ", self.c["white"]), self.sq(ai["gps"]), ("  LORA ", self.c["white"]), self.sq(ai["lora"]),
               ("  SDR ", self.c["white"]), self.sq(ai["sdr"]), ("  USB ", self.c["white"]), self.sq(ai["usb"]),
               ("   Power ", self.c["white"]), (ai["power"], self.c["yellow"])]
        if pw is not None and not self.ascii:
            n = int(round(clamp(pw / 10) * 10))
            aio += [(" " + "▪" * n, self.c["yellow"]), ("·" * (10 - n), self.c["dim"])]
        rows = [thr] + ([flags] if flags else []) + [aio,
                [("Screen ", self.c["white"]), self.sq(sc), (f" {sb}/{sm}", self.c["hi"]),
                 ("   Charging ", self.c["white"]), self.sq("ON" if d["bat"]["stat"] == "Charging" else "OFF")],
                [("Decoders ", self.c["white"]), (d["dec"], self.c["green"] if d["dec"] != "none" else self.c["dim"])],
                [("Radio temp ", self.c["white"]), (d["radio"], self.c["cyan"])]]
        for p in d["pcie"]:
            rows.append([("PCIe ", self.c["white"]), (p, self.c["hi"])])
        if ai.get("raw") and ai["gps"] == "N/A":
            rows.insert(2, [("aiov2  ", self.c["white"]), (ai["raw"], self.c["dim"])])
        r = y + 1
        for ln in rows:
            if r >= y + h - 1:
                break
            self.seq(r, ix, ln, iw)
            r += 1


_PLATFORM = None


def platform_short():
    global _PLATFORM
    if _PLATFORM is None:
        m = read_sys(P("/proc/device-tree/model")).replace("\x00", "")
        _PLATFORM = (m.replace("Raspberry Pi", "RPi").replace("Compute Module", "CM")[:28]) if m else "CM5/Linux"
    return _PLATFORM


# ───────────────────────────── principal ─────────────────────────────

def run(scr, a):
    curses.curs_set(0)
    scr.nodelay(True)
    scr.timeout(100)
    ui = UI(scr, a)
    col = DemoCollector(a) if a.demo else Collector(a)
    ui.tstats = col.tstats
    col.start()
    logger = Logger(a)
    peltier = a.peltier
    time.sleep(0.2)
    d = col.sample()
    ui.push(d)
    nxt = time.time() + a.interval
    while True:
        (ui.draw2 if ui.page == 2 else ui.draw)(d, peltier, logger)
        logger.write(d, peltier)
        while True:
            k = scr.getch()
            if k in (ord("q"), ord("Q"), 27):
                return
            if k in (ord("p"), ord("P")):
                peltier = "OFF" if peltier == "ON" else "ON"
                logger.force()                        # registra a troca na hora
                break
            if k in (ord("l"), ord("L")):
                logger.enabled = not logger.enabled
                logger.force()
                break
            if k in (ord("s"), ord("S")):
                col.smart.kick.set()
                col.aio.kick.set()
            if k in (9, curses.KEY_BTAB, ord("1"), ord("2")):
                ui.page = 1 if k == ord("1") else 2 if k == ord("2") else 3 - ui.page
                scr.clear()                           # redesenho completo na troca de página
                break
            if k == curses.KEY_RESIZE:
                break
            if time.time() >= nxt:
                d = col.sample()
                ui.push(d)
                nxt += a.interval
                if nxt < time.time():
                    nxt = time.time() + a.interval
                break


def env_num(name, default):
    v = num(os.environ.get(name))
    return v if v is not None else default


def build_args():
    p = argparse.ArgumentParser(
        description="uConsole CM5 HW Monitor — painel btop para temperaturas, bateria, fan, NVMe e AIO v2",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="As variáveis de ambiente do v3.7 continuam valendo (INTERVAL, LOG_FILE, LOG_INTERVAL, LOG_ENABLED, "
               "SMART_INTERVAL, AIOV2_INTERVAL, AIOV2_TIMEOUT, SPARK_LEN); as opções abaixo têm prioridade.")
    p.add_argument("-i", "--interval", type=float, default=env_num("INTERVAL", 1), help="segundos entre leituras (1)")
    p.add_argument("--log-file", default=os.environ.get("LOG_FILE", "memory_report.log"),
                   help="arquivo CSV (memory_report.log, na pasta do script)")
    p.add_argument("--log-interval", type=float, default=env_num("LOG_INTERVAL", 5), help="segundos entre linhas do CSV (5)")
    p.add_argument("--no-log", dest="log", action="store_false", default=os.environ.get("LOG_ENABLED", "1") == "1",
                   help="não gravar CSV (tecla l liga/desliga)")
    p.add_argument("--power-log", default=os.environ.get("POWER_LOG_FILE", "power_report.log"),
                   help="CSV de energia e de todos os sensores (power_report.log, na pasta do script; '' desliga)")
    p.add_argument("--smart-interval", type=float, default=env_num("SMART_INTERVAL", 30), help="SMART a cada N s (30)")
    p.add_argument("--aiov2-interval", type=float, default=env_num("AIOV2_INTERVAL", 3), help="aiov2_ctl a cada N s (3)")
    p.add_argument("--aiov2-timeout", type=float, default=env_num("AIOV2_TIMEOUT", 2),
                   help="tempo de captura do aiov2_ctl --watch (2)")
    p.add_argument("--spark-len", type=int, default=int(env_num("SPARK_LEN", 12)), help="pontos da sparkline do RP1 (12)")
    p.add_argument("--peltier", choices=["ON", "OFF"], default="ON", help="estado inicial do Peltier (ON)")
    p.add_argument("-a", "--ascii", action="store_true", help="só ASCII (terminais sem Unicode)")
    p.add_argument("-n", "--no-color", action="store_true", help="sem cores")
    p.add_argument("--demo", action="store_true", help="dados simulados, para ver a tela fora do uConsole")
    p.add_argument("-V", "--version", action="version", version=f"%(prog)s {VERSION}")
    a = p.parse_args()
    a.log_file = log_path(a.log_file)
    a.power_log = log_path(a.power_log) if a.power_log else ""
    a.interval = max(0.2, a.interval)
    return a


def main():
    a = build_args()
    os.environ.setdefault("ESCDELAY", "25")
    try:
        curses.wrapper(run, a)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
