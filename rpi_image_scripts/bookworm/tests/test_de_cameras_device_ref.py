"""Tests for de_cameras.py device names and module-level names.

Run: python3 -m pytest rpi_image_scripts/bookworm/tests/test_de_cameras_device_ref.py
 or: python3 -m unittest discover -s rpi_image_scripts/bookworm/tests

Why: commit ce25509 deleted DEVICE_PATH_RE and LOOPBACK_DRIVERS. Python
found the missing names only when the code ran, so the + on the Cockpit
cameras page failed with NameError (CA-0138).
"""
import ast
import builtins
import contextlib
import importlib.util
import io
import os
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                      "de_cameras.py")


def load_module():
    spec = importlib.util.spec_from_file_location("de_cameras", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


de_cameras = load_module()


def refused(raw):
    """True when normalize_device_ref() stops with the script's fail()."""
    with contextlib.redirect_stdout(io.StringIO()), \
            contextlib.redirect_stderr(io.StringIO()):
        try:
            de_cameras.normalize_device_ref(raw)
        except SystemExit:
            return True
    return False


class DeviceRefTest(unittest.TestCase):
    def test_by_path_link_is_kept(self):
        link = "/dev/v4l/by-path/platform-xhci-hcd.1-usb-0:2:1.0-video-index0"
        self.assertEqual(de_cameras.normalize_device_ref(link), link)

    def test_by_id_link_is_kept(self):
        link = "/dev/v4l/by-id/usb-046d_C270_HD_WEBCAM_200901010001-video-index0"
        self.assertEqual(de_cameras.normalize_device_ref(link), link)

    def test_video_node_forms(self):
        for raw in ("/dev/video0", "video0", "VIDEO0", "0", " /dev/video0 "):
            self.assertEqual(de_cameras.normalize_device_ref(raw), "/dev/video0", raw)

    def test_bad_paths_are_refused(self):
        for raw in ("/dev/v4l/../sda", "/dev/./video0", "/etc/passwd",
                    "/dev/video 0", "", "   ", None):
            self.assertTrue(refused(raw), repr(raw))


class ModuleNamesTest(unittest.TestCase):
    def test_every_loaded_name_is_defined(self):
        """Each name the script reads at module level or in a function
        exists in the module or in builtins. A deleted constant fails here."""
        with open(SCRIPT) as f:
            tree = ast.parse(f.read(), SCRIPT)
        local = set()
        for node in ast.walk(tree):
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                local.add(node.name)  # nested defs are not module attributes
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)):
                args = node.args
                for a in args.args + args.kwonlyargs + args.posonlyargs:
                    local.add(a.arg)
                if args.vararg:
                    local.add(args.vararg.arg)
                if args.kwarg:
                    local.add(args.kwarg.arg)
            elif isinstance(node, ast.Name) and isinstance(node.ctx, (ast.Store, ast.Del)):
                local.add(node.id)
            elif isinstance(node, ast.ExceptHandler) and node.name:
                local.add(node.name)
            elif isinstance(node, (ast.Import, ast.ImportFrom)):
                for alias in node.names:
                    local.add((alias.asname or alias.name).split(".")[0])
            elif isinstance(node, ast.arg):
                local.add(node.arg)
        known = set(vars(de_cameras)) | set(dir(builtins)) | local
        missing = sorted({n.id for n in ast.walk(tree)
                          if isinstance(n, ast.Name) and isinstance(n.ctx, ast.Load)
                          and n.id not in known})
        self.assertEqual(missing, [], "undefined names in de_cameras.py")


if __name__ == "__main__":
    unittest.main()
