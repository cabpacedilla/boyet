#!/usr/bin/env python3
"""
keylock-notify.py – production revision

Event-driven Caps Lock / Num Lock notifications for KDE Wayland.

Final correctness fixes:
- Race-free debounced LED reconciliation
- Independent Caps / Num LED capability tracking
- Explicit unknown initial state (None)
- Condition-based scheduler (no periodic polling)
- Deterministic notification worker shutdown
- Safe shutdown (no reconciliation during cleanup)
"""

import errno
import logging
import os
import queue
import selectors
import signal
import subprocess
import sys
import threading
import time
from typing import Dict, Optional

import evdev
import pyudev
from evdev import ecodes


# ------------------------------------------------------------
# CONFIGURATION
# ------------------------------------------------------------

APP_NAME = "Key Lock"
NOTIFICATION_TIMEOUT = "5000"
LED_SETTLE_DELAY = 0.06
LOG_FORMAT = "%(asctime)s %(levelname)s: %(message)s"

logging.basicConfig(
    level=logging.INFO,
    format=LOG_FORMAT,
    stream=sys.stderr,
)

# None = unknown / not yet synchronized
lock_state: Dict[str, Optional[bool]] = {
    "caps": None,
    "num": None,
}

devices: Dict[str, "evdev.InputDevice"] = {}
device_caps: Dict[str, Dict[str, bool]] = {}  # path -> {"caps": bool, "num": bool}

running = True
initializing = True
shutting_down = False

# Self-pipe for signal wakeup
wake_r = wake_w = None

# Debounced reconciliation (condition-based)
reconcile_cond = threading.Condition()
reconcile_deadline = 0.0
reconcile_reason = ""
preferred_device: Optional[str] = None   # path of device that triggered the event

# Notification worker
notify_queue: queue.Queue = queue.Queue(maxsize=2)
notify_thread: Optional[threading.Thread] = None


# ------------------------------------------------------------
# NOTIFICATION WORKER
# ------------------------------------------------------------

def notification_worker():
    while True:
        item = notify_queue.get()
        if item is None:
            break

        caps, num = item
        # Skip if still unknown
        if caps is None and num is None:
            continue

        status = (
            f"Caps Lock: {'ON' if caps else 'OFF'}\n"
            f"Num Lock: {'ON' if num else 'OFF'}"
        )
        try:
            subprocess.run(
                [
                    "notify-send",
                    "--app-name", APP_NAME,
                    "--expire-time", NOTIFICATION_TIMEOUT,
                    "Keyboard lock state",
                    status,
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=3,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            logging.warning("Notification failed: %s", exc)


def request_notify():
    if initializing or shutting_down:
        return
    # Keep only the newest state
    try:
        while True:
            notify_queue.get_nowait()
    except queue.Empty:
        pass
    try:
        notify_queue.put_nowait(
            (lock_state["caps"], lock_state["num"])
        )
    except queue.Full:
        pass


# ------------------------------------------------------------
# LED CAPABILITY & STATE
# ------------------------------------------------------------

def get_led_support(device) -> Dict[str, bool]:
    """Return which lock LEDs this device actually supports."""
    try:
        leds = set(device.capabilities(verbose=False).get(ecodes.EV_LED, []))
        return {
            "caps": ecodes.LED_CAPSL in leds,
            "num": ecodes.LED_NUML in leds,
        }
    except OSError:
        return {"caps": False, "num": False}


def read_led_state(device, support: Dict[str, bool]) -> Optional[Dict[str, Optional[bool]]]:
    """Read only the LEDs the device supports. Unsupported → None."""
    try:
        active = set(device.leds())
        return {
            "caps": (ecodes.LED_CAPSL in active) if support["caps"] else None,
            "num": (ecodes.LED_NUML in active) if support["num"] else None,
        }
    except OSError:
        return None


def aggregate_led_state(prefer_path: Optional[str] = None) -> Optional[Dict[str, Optional[bool]]]:
    """
    Build global state.
    - Prefer the device that generated the event (if still present).
    - For each lock, aggregate only from devices that support that LED.
    - Policy: ON if any supporting device reports ON.
    """
    caps_val: Optional[bool] = None
    num_val: Optional[bool] = None
    any_valid = False

    # First pass: preferred device
    ordered = []
    if prefer_path and prefer_path in devices:
        ordered.append(prefer_path)
    ordered.extend(p for p in devices if p != prefer_path)

    for path in ordered:
        dev = devices[path]
        support = device_caps.get(path, {"caps": False, "num": False})
        state = read_led_state(dev, support)
        if state is None:
            continue
        any_valid = True

        if state["caps"] is not None:
            if caps_val is None:
                caps_val = state["caps"]
            else:
                caps_val = caps_val or state["caps"]

        if state["num"] is not None:
            if num_val is None:
                num_val = state["num"]
            else:
                num_val = num_val or state["num"]

    if not any_valid:
        return None
    return {"caps": caps_val, "num": num_val}


def reconcile_state(reason: str = "", prefer_path: Optional[str] = None) -> bool:
    new_state = aggregate_led_state(prefer_path=prefer_path)
    if new_state is None:
        logging.debug("No valid LED state (%s)", reason)
        return False

    changed = (
        new_state["caps"] != lock_state["caps"]
        or new_state["num"] != lock_state["num"]
    )

    # Treat transition from None → value as synchronization, not user change
    was_unknown = lock_state["caps"] is None and lock_state["num"] is None

    if changed:
        lock_state.update(new_state)
        logging.info(
            "State updated (%s): Caps=%s Num=%s",
            reason, lock_state["caps"], lock_state["num"],
        )
        if not was_unknown:
            request_notify()
    return changed


# ------------------------------------------------------------
# DEBOUNCED RECONCILIATION (race-free, condition-based)
# ------------------------------------------------------------

def reconcile_scheduler():
    global reconcile_deadline, reconcile_reason, preferred_device

    while running:
        with reconcile_cond:
            while running and reconcile_deadline == 0.0:
                reconcile_cond.wait()

            if not running:
                break

            deadline = reconcile_deadline
            reason = reconcile_reason
            prefer = preferred_device

            now = time.monotonic()
            remaining = deadline - now
            if remaining > 0:
                reconcile_cond.wait(timeout=remaining)
                # After wait, re-check whether this deadline is still current
                if reconcile_deadline != deadline:
                    continue  # a newer request superseded us
            # We own this deadline
            reconcile_deadline = 0.0
            preferred_device = None

        # Perform outside the condition lock
        reconcile_state(reason=reason, prefer_path=prefer)


def schedule_reconcile(reason: str = "key-event", prefer_path: Optional[str] = None):
    global reconcile_deadline, reconcile_reason, preferred_device
    if shutting_down:
        return
    with reconcile_cond:
        reconcile_deadline = time.monotonic() + LED_SETTLE_DELAY
        reconcile_reason = reason
        if prefer_path:
            preferred_device = prefer_path
        reconcile_cond.notify()


# ------------------------------------------------------------
# DEVICE MANAGEMENT
# ------------------------------------------------------------

def is_keyboard(device) -> bool:
    try:
        keys = set(device.capabilities().get(ecodes.EV_KEY, []))
        return ecodes.KEY_CAPSLOCK in keys or ecodes.KEY_NUMLOCK in keys
    except OSError:
        return False


def add_device(path: str, selector: selectors.BaseSelector):
    if path in devices:
        return
    try:
        device = evdev.InputDevice(path)
        if not is_keyboard(device):
            device.close()
            return

        support = get_led_support(device)
        selector.register(device.fd, selectors.EVENT_READ, data=path)
        devices[path] = device
        device_caps[path] = support

        logging.info(
            "Monitoring keyboard: %s (%s) [caps_led=%s num_led=%s]",
            device.name, path, support["caps"], support["num"],
        )

        if not initializing and not shutting_down:
            schedule_reconcile(reason="device-added", prefer_path=path)
    except (OSError, PermissionError) as exc:
        logging.warning("Cannot access %s: %s", path, exc)


def remove_device(path: str, selector: selectors.BaseSelector, during_shutdown: bool = False):
    device = devices.pop(path, None)
    device_caps.pop(path, None)
    if device is None:
        return

    try:
        selector.unregister(device.fd)
    except (KeyError, ValueError, OSError):
        pass
    try:
        device.close()
    except OSError:
        pass

    logging.info("Keyboard disconnected: %s", path)

    if not during_shutdown and not initializing and not shutting_down:
        schedule_reconcile(reason="device-removed")


# ------------------------------------------------------------
# EVENT PROCESSING
# ------------------------------------------------------------

def process_event(event, path: str):
    if event.type != ecodes.EV_KEY or event.value != 1:
        return
    if event.code in (ecodes.KEY_CAPSLOCK, ecodes.KEY_NUMLOCK):
        schedule_reconcile(reason="key-event", prefer_path=path)


# ------------------------------------------------------------
# SIGNALS
# ------------------------------------------------------------

def stop_handler(signum, frame):
    global running, shutting_down
    running = False
    shutting_down = True
    logging.info("Shutdown signal: %s", signum)
    try:
        os.write(wake_w, b"\0")
    except OSError:
        pass
    with reconcile_cond:
        reconcile_cond.notify_all()


# ------------------------------------------------------------
# MAIN
# ------------------------------------------------------------

def main() -> int:
    global wake_r, wake_w, initializing, running, shutting_down, notify_thread

    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_r, False)
    os.set_blocking(wake_w, False)

    signal.signal(signal.SIGTERM, stop_handler)
    signal.signal(signal.SIGINT, stop_handler)

    notify_thread = threading.Thread(target=notification_worker, daemon=False)
    notify_thread.start()
    threading.Thread(target=reconcile_scheduler, daemon=True).start()

    context = pyudev.Context()
    selector = selectors.DefaultSelector()

    monitor = pyudev.Monitor.from_netlink(context)
    monitor.filter_by(subsystem="input")
    monitor.start()

    selector.register(monitor.fileno(), selectors.EVENT_READ, data="udev")
    selector.register(wake_r, selectors.EVENT_READ, data="wake")

    try:
        # ---- Discovery ----
        initializing = True
        for device in context.list_devices(subsystem="input"):
            path = device.device_node
            if path and path.startswith("/dev/input/event"):
                add_device(path, selector)

        new_state = aggregate_led_state()
        if new_state is not None:
            lock_state.update(new_state)

        logging.info(
            "Initial state: Caps=%s Num=%s",
            lock_state["caps"], lock_state["num"],
        )
        if not devices:
            logging.warning("No accessible keyboards at startup – waiting for hotplug.")

        initializing = False
        logging.info("Event listener started.")

        # ---- Main loop ----
        while running:
            for key, mask in selector.select():
                if not running:
                    break

                if key.data == "wake":
                    try:
                        os.read(wake_r, 1)
                    except OSError:
                        pass
                    continue

                if key.data == "udev":
                    udev_dev = monitor.poll(timeout=0)
                    if udev_dev is None:
                        continue
                    path = udev_dev.device_node
                    if not path:
                        continue
                    if udev_dev.action == "add":
                        add_device(path, selector)
                    elif udev_dev.action == "remove":
                        remove_device(path, selector)
                    continue

                path = key.data
                device = devices.get(path)
                if device is None:
                    continue
                try:
                    for event in device.read():
                        process_event(event, path)
                except BlockingIOError:
                    continue
                except OSError as exc:
                    if exc.errno in (errno.ENODEV, errno.EIO, errno.EBADF):
                        remove_device(path, selector)
                    else:
                        logging.warning("Input error on %s: %s", path, exc)
                        remove_device(path, selector)

    finally:
        shutting_down = True
        running = False
        with reconcile_cond:
            reconcile_cond.notify_all()

        # Deterministic notification shutdown
        try:
            notify_queue.put(None, timeout=1.0)
        except queue.Full:
            pass
        if notify_thread is not None:
            notify_thread.join(timeout=2.0)

        for path in list(devices):
            remove_device(path, selector, during_shutdown=True)

        selector.close()
        try:
            os.close(wake_r)
            os.close(wake_w)
        except OSError:
            pass
        logging.info("Event listener stopped.")

    return 0


if __name__ == "__main__":
    sys.exit(main())
