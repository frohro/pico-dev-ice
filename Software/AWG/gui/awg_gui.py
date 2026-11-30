#!/usr/bin/env python3
"""PySide6 control GUI for the Pico-Dev-iCE AWG."""

from __future__ import annotations

import math
import sys

try:
    from PySide6.QtWidgets import (
        QApplication, QWidget, QVBoxLayout, QHBoxLayout, QLabel,
        QComboBox, QDoubleSpinBox, QSpinBox, QPushButton, QCheckBox,
        QMessageBox,
    )
except ImportError as exc:  # pragma: no cover
    raise SystemExit("PySide6 is required: pip install PySide6 pyserial") from exc

import pyqtgraph as pg

ROOT = __file__.replace("gui/awg_gui.py", "")
sys.path.insert(0, ROOT)

from awg_protocol import frequency_to_fcw, status_has_ready_fpga  # noqa: E402
from gui.awg_serial import AwgSerial  # noqa: E402


class AwgWindow(QWidget):
    def __init__(self) -> None:
        super().__init__()
        self.setWindowTitle("Pico-Dev-iCE Arbitrary Waveform Generator")
        self.serial = AwgSerial()
        self.connected = False

        layout = QVBoxLayout(self)
        controls = QHBoxLayout()

        self.status = QLabel("Disconnected")
        controls.addWidget(self.status)

        self.connect_button = QPushButton("Connect")
        controls.addWidget(self.connect_button)

        self.waveform = QComboBox()
        self.waveform.addItems(["sine", "square", "triangle", "sawtooth"])
        controls.addWidget(QLabel("Waveform"))
        controls.addWidget(self.waveform)

        self.frequency = QDoubleSpinBox()
        self.frequency.setRange(0.1, 15_360_000.0)
        self.frequency.setDecimals(3)
        self.frequency.setValue(1000.0)
        self.frequency.setSuffix(" Hz")
        controls.addWidget(QLabel("Frequency"))
        controls.addWidget(self.frequency)

        self.amplitude = QSpinBox()
        self.amplitude.setRange(0, 255)
        self.amplitude.setValue(255)
        controls.addWidget(QLabel("Amplitude code"))
        controls.addWidget(self.amplitude)

        self.output = QCheckBox("Output enable")
        controls.addWidget(self.output)

        self.phase_reset = QPushButton("Reset phase")
        controls.addWidget(self.phase_reset)
        layout.addLayout(controls)

        self.plot = pg.PlotWidget(title="Ideal waveform preview")
        self.plot.showGrid(x=True, y=True)
        self.plot.setLabel("bottom", "Cycle")
        self.plot.setLabel("left", "Amplitude")
        self.plot.setYRange(-1.1, 1.1)
        layout.addWidget(self.plot)

        self.connect_button.clicked.connect(self.toggle_connection)
        self.waveform.currentTextChanged.connect(self.apply_settings)
        self.frequency.valueChanged.connect(self.apply_settings)
        self.amplitude.valueChanged.connect(self.apply_settings)
        self.output.toggled.connect(self.toggle_output)
        self.phase_reset.clicked.connect(self.reset_phase)

        self.preview()

    def toggle_connection(self) -> None:
        if self.connected:
            self.serial.close()
            self.connected = False
            self.status.setText("Disconnected")
            self.connect_button.setText("Connect")
            self.output.setChecked(False)
            return

        try:
            self.serial.open()
            self.serial.send("VER")
            status = self.serial.send("STATUS")
            if not status_has_ready_fpga(status):
                raise RuntimeError(
                    "FPGA bitstream is not loaded; load gateware/awg.bin with DFU first"
                )
            self.serial.send("OUTPUT,0")
            self.connected = True
            self.status.setText("AWG connected")
            self.connect_button.setText("Disconnect")
            self.apply_settings()
        except Exception as exc:
            QMessageBox.critical(self, "AWG connection error", str(exc))

    def toggle_output(self, checked: bool) -> None:
        if checked:
            answer = QMessageBox.question(
                self, "Enable AWG output",
                "Is the AWG output safely connected to the scope/load?",
            )
            if answer != QMessageBox.Yes:
                self.output.blockSignals(True)
                self.output.setChecked(False)
                self.output.blockSignals(False)
                return
        if not self.connected:
            return
        try:
            self.serial.send("OUTPUT,1" if checked else "OUTPUT,0")
        except Exception as exc:
            QMessageBox.critical(self, "AWG output error", str(exc))
            self.output.setChecked(False)

    def apply_settings(self) -> None:
        self.preview()
        if not self.connected:
            return

        try:
            name = self.waveform.currentText()
            frequency = int(round(self.frequency.value()))
            fcw = frequency_to_fcw(frequency)
            self.serial.send(f"WAVE,{name}")
            self.serial.send(f"FCW,{fcw}")
            self.serial.send(f"AMP,{self.amplitude.value()}")
            self.serial.send("TEST,3")
        except Exception as exc:
            self.status.setText(f"Error: {exc}")

    def reset_phase(self) -> None:
        if self.connected:
            try:
                self.serial.send("PHASE,RESET")
            except Exception as exc:
                QMessageBox.critical(self, "Phase reset error", str(exc))

    def preview(self) -> None:
        count = 256
        x = [i / count for i in range(count)]
        name = self.waveform.currentText()
        if name == "sine":
            y = [math.sin(2 * math.pi * value) for value in x]
        elif name == "square":
            y = [1.0 if value < 0.5 else -1.0 for value in x]
        elif name == "triangle":
            y = [1.0 - 4.0 * abs(value - 0.5) for value in x]
        else:
            y = [2.0 * value - 1.0 for value in x]
        scale = self.amplitude.value() / 255.0
        self.plot.clear()
        self.plot.plot(x, [value * scale for value in y], pen=pg.mkPen("c", width=2))

    def closeEvent(self, event) -> None:
        if self.connected:
            try:
                self.serial.close()
            except Exception:
                pass
        event.accept()


def main() -> int:
    app = QApplication(sys.argv)
    window = AwgWindow()
    window.resize(900, 520)
    window.show()
    return app.exec()


if __name__ == "__main__":
    raise SystemExit(main())
