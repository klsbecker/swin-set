#!/usr/bin/env python3
"""Drive the Connect IQ simulator window over X11 (Xwayland) with no extra deps.

The simulator must run with GDK_BACKEND=x11 (see ~/.local/bin/ciq-simulator).

  sim.py shot OUT.png [--full]    screenshot of the watch display (or whole window)
  sim.py press KEY [MS]           press a watch button (via XTest keyboard): enter, up, down, esc, menu
                                  (MS = hold time, default 120; menu = hold up 1500)
"""
import ctypes
import ctypes.util
import json
import os
import sys
import time

from PIL import Image

DEVICE = os.environ.get("CIQ_DEVICE", "fr235")
DEV_DIR = os.path.expanduser(f"~/.Garmin/ConnectIQ/Devices/{DEVICE}")

x11 = ctypes.CDLL(ctypes.util.find_library("X11"))
xtst = ctypes.CDLL(ctypes.util.find_library("Xtst"))

Window = ctypes.c_ulong
x11.XOpenDisplay.restype = ctypes.c_void_p
x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
x11.XDefaultRootWindow.restype = Window
x11.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
x11.XQueryTree.argtypes = [ctypes.c_void_p, Window, ctypes.POINTER(Window), ctypes.POINTER(Window),
                           ctypes.POINTER(ctypes.POINTER(Window)), ctypes.POINTER(ctypes.c_uint)]
x11.XFetchName.argtypes = [ctypes.c_void_p, Window, ctypes.POINTER(ctypes.c_char_p)]
x11.XTranslateCoordinates.argtypes = [ctypes.c_void_p, Window, Window, ctypes.c_int, ctypes.c_int,
                                      ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
                                      ctypes.POINTER(Window)]
x11.XGetImage.restype = ctypes.c_void_p
x11.XGetImage.argtypes = [ctypes.c_void_p, Window, ctypes.c_int, ctypes.c_int, ctypes.c_uint,
                          ctypes.c_uint, ctypes.c_ulong, ctypes.c_int]
x11.XGetPixel.restype = ctypes.c_ulong
x11.XGetPixel.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
x11.XDestroyImage = None  # macro in C; leak is fine for a short-lived tool
x11.XRaiseWindow.argtypes = [ctypes.c_void_p, Window]
x11.XFlush.argtypes = [ctypes.c_void_p]
x11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
x11.XWarpPointer.argtypes = [ctypes.c_void_p, Window, Window, ctypes.c_int, ctypes.c_int,
                             ctypes.c_uint, ctypes.c_uint, ctypes.c_int, ctypes.c_int]
xtst.XTestFakeButtonEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]
xtst.XTestFakeMotionEvent.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_ulong]


class XWindowAttributes(ctypes.Structure):
    _fields_ = [("x", ctypes.c_int), ("y", ctypes.c_int), ("width", ctypes.c_int), ("height", ctypes.c_int),
                ("border_width", ctypes.c_int), ("depth", ctypes.c_int), ("visual", ctypes.c_void_p),
                ("root", Window), ("class", ctypes.c_int), ("bit_gravity", ctypes.c_int),
                ("win_gravity", ctypes.c_int), ("backing_store", ctypes.c_int),
                ("backing_planes", ctypes.c_ulong), ("backing_pixel", ctypes.c_ulong),
                ("save_under", ctypes.c_int), ("colormap", ctypes.c_ulong),
                ("map_installed", ctypes.c_int), ("map_state", ctypes.c_int),
                ("all_event_masks", ctypes.c_long), ("your_event_mask", ctypes.c_long),
                ("do_not_propagate_mask", ctypes.c_long), ("override_redirect", ctypes.c_int),
                ("screen", ctypes.c_void_p)]


x11.XGetWindowAttributes.argtypes = [ctypes.c_void_p, Window, ctypes.POINTER(XWindowAttributes)]

dpy = x11.XOpenDisplay(None)
if not dpy:
    sys.exit("cannot open X display")
root = x11.XDefaultRootWindow(dpy)


def children(w):
    r, p = Window(), Window()
    kids = ctypes.POINTER(Window)()
    n = ctypes.c_uint()
    if not x11.XQueryTree(dpy, w, ctypes.byref(r), ctypes.byref(p), ctypes.byref(kids), ctypes.byref(n)):
        return []
    return [kids[i] for i in range(n.value)]


def name(w):
    s = ctypes.c_char_p()
    if x11.XFetchName(dpy, w, ctypes.byref(s)) and s.value:
        return s.value.decode(errors="replace")
    return ""


def find_canvas():
    """Largest mapped window that sits inside the 'Connect IQ Device Simulator' toplevel."""
    best = None
    stack = [(w, False) for w in children(root)]
    while stack:
        w, inside = stack.pop()
        inside = inside or "Simulator" in name(w)
        a = XWindowAttributes()
        x11.XGetWindowAttributes(dpy, w, ctypes.byref(a))
        if inside and a.map_state == 2:
            area = a.width * a.height
            if best is None or area > best[1]:
                best = (w, area)
        stack.extend((c, inside) for c in children(w))
    if best is None:
        sys.exit("simulator window not found (is it running with GDK_BACKEND=x11?)")
    return best[0]


def toplevel_sim():
    for w in children(root):
        stack = [w]
        while stack:
            c = stack.pop()
            if "Simulator" in name(c):
                return c
            stack.extend(children(c))
    sys.exit("simulator window not found")


def geometry(w):
    a = XWindowAttributes()
    x11.XGetWindowAttributes(dpy, w, ctypes.byref(a))
    x, y, child = ctypes.c_int(), ctypes.c_int(), Window()
    x11.XTranslateCoordinates(dpy, w, root, 0, 0, ctypes.byref(x), ctypes.byref(y), ctypes.byref(child))
    return x.value, y.value, a.width, a.height


def grab(w):
    x, y, wd, ht = geometry(w)
    img = x11.XGetImage(dpy, w, 0, 0, wd, ht, 0xFFFFFFFF, 2)  # ZPixmap
    if not img:
        sys.exit("XGetImage failed")
    # XImage: read the data pointer and bytes_per_line from the struct.
    class XImage(ctypes.Structure):
        _fields_ = [("width", ctypes.c_int), ("height", ctypes.c_int), ("xoffset", ctypes.c_int),
                    ("format", ctypes.c_int), ("data", ctypes.c_void_p), ("byte_order", ctypes.c_int),
                    ("bitmap_unit", ctypes.c_int), ("bitmap_bit_order", ctypes.c_int),
                    ("bitmap_pad", ctypes.c_int), ("depth", ctypes.c_int), ("bytes_per_line", ctypes.c_int),
                    ("bits_per_pixel", ctypes.c_int)]
    xi = XImage.from_address(img)
    raw = ctypes.string_at(xi.data, xi.bytes_per_line * ht)
    return Image.frombuffer("RGBX", (wd, ht), raw, "raw", "BGRX", xi.bytes_per_line, 1).convert("RGB")


def device_layout():
    with open(os.path.join(DEV_DIR, "simulator.json")) as f:
        return json.load(f)


def watch_origin(full):
    """Offset of the device bitmap inside the canvas, found by template match on its corner."""
    lay = device_layout()
    dev = Image.open(os.path.join(DEV_DIR, lay["image"]) if "image" in lay and isinstance(lay["image"], str)
                     else os.path.join(DEV_DIR, next(f for f in os.listdir(DEV_DIR) if f.endswith(".png"))))
    dev = dev.convert("RGB")
    # Cheap match: try offsets that center the device image, then fall back to a scan.
    W, H = full.size
    dw, dh = dev.size
    cands = [((W - dw) // 2, (H - dh) // 2), (0, 0)]
    probe_pts = [(lay["keys"][0]["location"]["x"] + 5, lay["keys"][0]["location"]["y"] + 5),
                 (dw // 2, 5), (5, dh // 2), (dw // 2, dh - 5)]

    def score(ox, oy):
        s = 0
        for px, py in probe_pts:
            if 0 <= ox + px < W and 0 <= oy + py < H:
                a = full.getpixel((ox + px, oy + py))
                b = dev.getpixel((px, py))
                s += sum(abs(i - j) for i, j in zip(a, b))
            else:
                s += 999
        return s

    best = min(cands, key=lambda c: score(*c))
    if score(*best) > 60:
        best = min(((ox, oy) for ox in range(0, max(1, W - dw + 1), 2) for oy in range(0, max(1, H - dh + 1), 2)),
                   key=lambda c: score(*c))
    return best, lay


def cmd_shot(out, full_window=False):
    canvas = find_canvas()
    full = grab(canvas)
    if full_window:
        full.save(out)
        return
    (ox, oy), lay = watch_origin(full)
    d = lay["display"]["location"]
    full.crop((ox + d["x"], oy + d["y"], ox + d["x"] + d["width"], oy + d["y"] + d["height"])).resize(
        (d["width"] * 2, d["height"] * 2), Image.NEAREST).save(out)


KEYSYMS = {"enter": b"Return", "esc": b"Escape", "up": b"Up", "down": b"Down"}
x11.XStringToKeysym.restype = ctypes.c_ulong
x11.XKeysymToKeycode.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
x11.XSetInputFocus.argtypes = [ctypes.c_void_p, Window, ctypes.c_int, ctypes.c_ulong]
xtst.XTestFakeKeyEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]


def cmd_press(key, hold_ms=None):
    """XTest mouse clicks never reach GTK3 here, but keyboard events do: the simulator
    maps Enter/Escape/Up/Down to the watch buttons. Focus the window first."""
    if key == "menu":
        key, hold_ms = "up", hold_ms or 1500
    x11.XRaiseWindow(dpy, toplevel_sim())
    x11.XSetInputFocus(dpy, client_window(), 1, 0)  # RevertToPointerRoot, CurrentTime
    x11.XSync(dpy, 0)
    time.sleep(0.3)
    # A bare Shift tap first: without it the first Enter/Esc after an app (re)load loses its release.
    tap(b"Shift_L", 40)
    time.sleep(0.2)
    tap(KEYSYMS[key], hold_ms or 120)


def tap(keysym, hold_ms):
    kc = x11.XKeysymToKeycode(dpy, x11.XStringToKeysym(keysym))
    xtst.XTestFakeKeyEvent(dpy, kc, 1, 0)
    x11.XFlush(dpy)
    time.sleep(hold_ms / 1000.0)
    xtst.XTestFakeKeyEvent(dpy, kc, 0, 0)
    x11.XSync(dpy, 0)
    time.sleep(0.15)


def client_window():
    """The simulator's own toplevel."""
    stack = list(children(root))
    while stack:
        w = stack.pop()
        if "Simulator" in name(w) and not any("Simulator" in name(c) for c in children(w)):
            return w
        stack.extend(children(w))
    sys.exit("simulator client window not found")


if __name__ == "__main__":
    a = sys.argv[1:]
    if not a:
        sys.exit(__doc__)
    if a[0] == "shot":
        cmd_shot(a[1], "--full" in a)
    elif a[0] == "press":
        cmd_press(a[1], int(a[2]) if len(a) > 2 else None)
    else:
        sys.exit(__doc__)
