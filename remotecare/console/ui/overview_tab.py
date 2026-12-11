"""System information overview."""
from __future__ import annotations

import html
import time

from PySide6.QtWidgets import QHBoxLayout, QPushButton, QTextBrowser, QVBoxLayout, QWidget

from .util import fmt_time, human_bytes, human_duration


def _bar(pct: float) -> str:
    pct = max(0.0, min(100.0, float(pct or 0)))
    color = "#3c9" if pct < 70 else ("#e90" if pct < 90 else "#d33")
    return (f'<table width="200" cellspacing="0" cellpadding="0" style="border:1px solid #888"><tr>'
            f'<td width="{max(1, int(pct * 2))}" bgcolor="{color}">&nbsp;</td><td></td></tr></table>')


class OverviewTab(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        lay = QVBoxLayout(self)
        top = QHBoxLayout()
        b = QPushButton("Refresh")
        b.clicked.connect(self.refresh)
        top.addStretch(1)
        top.addWidget(b)
        lay.addLayout(top)
        self.view = QTextBrowser()
        lay.addWidget(self.view)

    def activate(self):
        self.refresh()

    def deactivate(self):
        pass

    def refresh(self):
        if not self.win.online:
            self.render_offline()
            return
        self.win.bridge.request(self.win.conn, "sys.info", ok=self.render,
                                err=lambda e: self.view.setHtml(f"<p>Error: {html.escape(str(e))}</p>"))

    def render_offline(self):
        info = self.win.info
        self.view.setHtml(f"<h2>{html.escape(info.get('name', ''))}</h2><p><b>Offline.</b> "
                          f"{html.escape(info.get('os_version', ''))}</p>")

    def render(self, d: dict):
        e = html.escape
        info = self.win.conn.info
        rows = [
            ("Computer", d.get("hostname")), ("Operating system", d.get("platform")),
            ("OS version", d.get("version")), ("Architecture", d.get("machine")),
            ("Processor", f"{d.get('processor')} - {d.get('cpu_physical')} cores / {d.get('cpu_logical')} threads"
             + (f" @ {d['cpu_freq_mhz']:.0f} MHz" if d.get("cpu_freq_mhz") else "")),
            ("Boot time", f"{fmt_time(d.get('boot_time'))} (up {human_duration(time.time() - d.get('boot_time', time.time()))})"),
            ("Agent", f"{info.get('agent_version')} ({info.get('agent_platform')}), PID {d.get('agent_pid')}, "
                      f"user {info.get('user')}"),
            ("Connected from", self.win.conn.address),
        ]
        if d.get("battery"):
            rows.append(("Battery", f"{d['battery']['percent']:.0f}% {'(charging)' if d['battery']['plugged'] else ''}"))
        h = [f"<h2>{e(info.get('name', ''))}</h2><table cellpadding='3'>"]
        h += [f"<tr><td><b>{e(k)}</b></td><td>{e(str(v))}</td></tr>" for k, v in rows]
        h.append("</table><h3>Usage</h3><table cellpadding='3'>")
        h.append(f"<tr><td><b>CPU</b></td><td>{_bar(d.get('cpu_percent'))}</td><td>{d.get('cpu_percent')}%</td></tr>")
        h.append(f"<tr><td><b>Memory</b></td><td>{_bar(d.get('mem_percent'))}</td>"
                 f"<td>{human_bytes(d.get('mem_used'))} / {human_bytes(d.get('mem_total'))}</td></tr>")
        if d.get("swap_total"):
            pct = 100 * d["swap_used"] / d["swap_total"]
            h.append(f"<tr><td><b>Swap</b></td><td>{_bar(pct)}</td>"
                     f"<td>{human_bytes(d['swap_used'])} / {human_bytes(d['swap_total'])}</td></tr>")
        h.append("</table><h3>Disks</h3><table cellpadding='3'>")
        for dk in d.get("disks", []):
            h.append(f"<tr><td><b>{e(dk['mount'])}</b> <small>{e(dk['device'])} {e(dk['fstype'])}</small></td>"
                     f"<td>{_bar(dk['percent'])}</td><td>{human_bytes(dk['free'])} free of "
                     f"{human_bytes(dk['total'])}</td></tr>")
        h.append("</table><h3>Network</h3><table cellpadding='3'>")
        for n in d.get("network", []):
            h.append(f"<tr><td><b>{e(n['name'])}</b></td><td>{'up' if n.get('up') else 'down'}</td>"
                     f"<td>{e(', '.join(n.get('addresses', [])))}</td><td>{e(n.get('mac', ''))}</td></tr>")
        h.append("</table><h3>Logged-in users</h3><ul>")
        for u in d.get("users", []):
            h.append(f"<li>{e(u['name'])} {e(u.get('terminal') or '')} {e(u.get('host') or '')} "
                     f"since {fmt_time(u.get('started'))}</li>")
        h.append("</ul>")
        self.view.setHtml("".join(h))
