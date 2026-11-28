#! /usr/bin/env python3
#-----------------------------------------------------------------------
# Description:  Guard for xdsl_ccpp builds (xdsl-ccpp BACKLOG capgen-free-build,
#               step F): an xdsl_ccpp build must use no part of ccpp_framework.
#               Capgen builds still import it, on first use only
#               (cam_autogen._capgen_framework).
#
# Assumptions:
#
# Command line arguments: none
#
# Usage: python test_capgen_free_guard.py      # run the unit tests
#-----------------------------------------------------------------------

"""Test that CAM-SIMA's xdsl_ccpp build path never touches ccpp_framework"""

import ast
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest

_CURRDIR = os.path.abspath(os.path.dirname(__file__))
_CAM_ROOT = os.path.abspath(os.path.join(_CURRDIR, os.pardir, os.pardir, os.pardir))
_CIME_CONFIG = os.path.join(_CAM_ROOT, "cime_config")
_SRC_DATA = os.path.join(_CAM_ROOT, "src", "data")
_FRAMEWORK_SCRIPTS = os.path.join(_CAM_ROOT, "ccpp_framework", "scripts")
_SAMPLES = os.path.join(_CURRDIR, "sample_files")

# The modules an xdsl_ccpp build imports (cam_config imports cam_autogen,
# which imports the rest; the adapters are imported on the xdsl_ccpp path).
_XDSL_PATH_MODULES = [
    os.path.join(_CIME_CONFIG, "cam_autogen.py"),
    os.path.join(_CIME_CONFIG, "create_readnl_files.py"),
    os.path.join(_CIME_CONFIG, "hist_config.py"),
    os.path.join(_CIME_CONFIG, "cam_build_cache.py"),
    os.path.join(_SRC_DATA, "generate_registry_data.py"),
    os.path.join(_SRC_DATA, "write_init_files.py"),
    os.path.join(_SRC_DATA, "write_restart_physics.py"),
    os.path.join(_SRC_DATA, "host_meta.py"),
    os.path.join(_SRC_DATA, "host_meta_xdsl_ccpp.py"),
    os.path.join(_SRC_DATA, "resolved_var.py"),
    os.path.join(_SRC_DATA, "resolved_var_xdsl_ccpp.py"),
]

try:
    import xdsl_ccpp  # pylint: disable=unused-import
    _HAVE_XDSL_CCPP = True
except ImportError:
    _HAVE_XDSL_CCPP = False
# end try

def _framework_module_names():
    """Top-level module and package names in ccpp_framework/scripts"""
    names = set()
    for entry in os.listdir(_FRAMEWORK_SCRIPTS):
        path = os.path.join(_FRAMEWORK_SCRIPTS, entry)
        if entry.endswith(".py"):
            names.add(entry[:-3])
        elif os.path.isfile(os.path.join(path, "__init__.py")):
            names.add(entry)
        # end if
    # end for
    # Modules ccpp_framework's packages put on sys.path themselves
    for pkg in ("parse_tools", "fortran_tools", "metadata"):
        pkg_dir = os.path.join(_FRAMEWORK_SCRIPTS, pkg)
        if os.path.isdir(pkg_dir):
            names.update(e[:-3] for e in os.listdir(pkg_dir) if e.endswith(".py"))
        # end if
    # end for
    names.discard("__init__")
    return names

def _module_level_imports(path):
    """Top-level module names imported when <path> is imported: every import
    statement outside function and class bodies (try/if blocks included)"""
    with open(path, encoding="utf-8") as fhandle:
        tree = ast.parse(fhandle.read(), filename=path)
    # end with
    found = []
    todo = list(tree.body)
    while todo:
        node = todo.pop()
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            continue
        # end if
        if isinstance(node, ast.Import):
            found += [(alias.name.split(".")[0], node.lineno) for alias in node.names]
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
            found.append((node.module.split(".")[0], node.lineno))
        # end if
        todo.extend(ast.iter_child_nodes(node))
    # end while
    return found

# Run in a fresh interpreter: any import from ccpp_framework raises, and at the
# end nothing from it may be loaded or on sys.path.
_RUNTIME_CHECK = textwrap.dedent("""
    import importlib.abc, importlib.machinery, logging, os, sys
    cam_root, samples, out = sys.argv[1:4]
    framework = os.path.join(cam_root, "ccpp_framework") + os.sep

    class NoFramework(importlib.abc.MetaPathFinder):
        def find_spec(self, name, path, target=None):
            spec = importlib.machinery.PathFinder.find_spec(name, path)
            if spec and spec.origin and spec.origin.startswith(framework):
                raise ImportError(f"xdsl_ccpp build imported ccpp_framework: {name}")
            return None
    sys.meta_path.insert(0, NoFramework())

    sys.path.insert(0, os.path.join(cam_root, "cime_config"))
    import cam_autogen
    import hist_config, cam_build_cache  # pylint: disable=unused-import
    from generate_registry_data import gen_registry
    from create_readnl_files import gen_namelist_files
    from xdsl_ccpp.frontend import py_api

    log = logging.getLogger("guard")
    log.addHandler(logging.NullHandler())
    log.setLevel(logging.ERROR)
    src_mods = os.path.join(out, "SourceMods")
    os.makedirs(src_mods)
    # Registry, with host metadata files read by xdsl_ccpp
    retcode, *_ = gen_registry(os.path.join(samples, "reg_good_complete.xml"), "se", out,
                               2, src_mods, cam_root, logger=log,
                               error_on_no_validate=True, ccpp_generator="xdsl_ccpp")
    assert retcode == 0, retcode
    # Scheme discovery, as cam_autogen does it for xdsl_ccpp
    schemes = cam_autogen._find_metadata_files([os.path.join(samples, "shared_files")],
                                               py_api.metadata_table_names)
    assert "temp_adjust" in schemes, sorted(schemes)
    # Namelist readers
    gen_namelist_files(["--namelist-file-arg",
                        "banana:" + os.path.join(samples, "banana_namelist.xml"),
                        "--namelist-read-mod", "cam_ccpp_scheme_namelists"], out, log)

    loaded = sorted(m for m, mod in list(sys.modules.items())
                    if (getattr(mod, "__file__", None) or "").startswith(framework))
    assert not loaded, f"ccpp_framework modules loaded: {loaded}"
    on_path = [p for p in sys.path if p.startswith(framework.rstrip(os.sep))]
    assert not on_path, f"ccpp_framework on sys.path: {on_path}"
    print("OK")
""")

class CapgenFreeGuardTest(unittest.TestCase):
    """Tests that the xdsl_ccpp build path uses no part of ccpp_framework"""

    def test_no_module_level_framework_imports(self):
        """No module on the xdsl_ccpp path imports a ccpp_framework module when
        it is imported (capgen-only imports belong inside functions)"""
        framework = _framework_module_names()
        self.assertIn("parse_tools", framework)  # the scan found the framework
        offenders = []
        for path in _XDSL_PATH_MODULES:
            for name, lineno in _module_level_imports(path):
                if name in framework:
                    offenders.append(f"{os.path.relpath(path, _CAM_ROOT)}:{lineno}: {name}")
                # end if
            # end for
        # end for
        self.assertEqual(offenders, [], msg="module-level ccpp_framework imports")

    @unittest.skipUnless(_HAVE_XDSL_CCPP, "xdsl_ccpp is not installed")
    def test_xdsl_ccpp_path_runs_without_framework(self):
        """Registry generation, scheme discovery and namelist readers, as in an
        xdsl_ccpp build, with every ccpp_framework import made to fail"""
        with tempfile.TemporaryDirectory() as out:
            result = subprocess.run([sys.executable, "-c", _RUNTIME_CHECK,
                                     _CAM_ROOT, _SAMPLES, out],
                                    capture_output=True, text=True, check=False)
        # end with
        self.assertEqual(result.returncode, 0, msg=result.stderr[-3000:])
        self.assertEqual(result.stdout.strip().splitlines()[-1], "OK")

if __name__ == '__main__':
    unittest.main()
