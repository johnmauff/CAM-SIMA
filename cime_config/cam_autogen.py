'''
Location of CAM's "generate" routines,
which are used to autogenerate fortran
source code based off of the registry
and physics suites chosen by the user.

To run doctests on this file: python cam_autogen.py
'''

########################################
# Import needed python libraries/modules
########################################

# Python library imports
import sys
import os
import logging
import shutil
import filecmp
import glob
import re
import subprocess
import hashlib
import shlex
import xml.etree.ElementTree as _ET

#pylint: disable=wrong-import-position

_CIME_CONFIG_DIR = os.path.dirname(os.path.abspath(__file__))
_CAM_ROOT_DIR = os.path.dirname(_CIME_CONFIG_DIR)
_REG_GEN_DIR = os.path.abspath(os.path.join(_CAM_ROOT_DIR, "src", "data"))
# ccpp_framework's scripts: capgen builds only, imported on first use
# (_capgen_framework); an xdsl_ccpp build never puts them on sys.path.
_CCPP_FRAMEWORK_DIR = os.path.join(_CAM_ROOT_DIR, "ccpp_framework", "scripts")
# Add registry generator path to python path:
sys.path.append(_REG_GEN_DIR)

# Generator helpers (this directory):
if _CIME_CONFIG_DIR not in sys.path:
    sys.path.append(_CIME_CONFIG_DIR)
# end if
from cam_gen_tools import read_xml_file

# Import needed registry and other src/data scripts:
from generate_registry_data import gen_registry
from write_init_files import write_init_files
# Neither ResolvedVar adapter is imported here: resolved_var_capgen.py pulls
# in ccpp_framework (capgen builds only, see _capgen_framework) and
# resolved_var_xdsl_ccpp.py pulls in xdsl_ccpp, an optional dependency capgen
# builds must not require (imported lazily in _resolved_vars_adapter).
from write_restart_physics import write_restart_physics
from create_readnl_files import gen_namelist_files

###############################################################################

class CamAutoGenError(ValueError):
    """Class used to handle CAM config errors
    (e.g., log user errors without backtrace)"""

###############################################################################

#pylint: enable=wrong-import-position
# Cleanup python path
sys.path.remove(_REG_GEN_DIR)

# ccpp_framework (capgen builds only). The functions below import it on
# first call, so an xdsl_ccpp build never imports it or puts it on sys.path
# (capgen-free-build step F; test_capgen_free_guard.py checks it).
_CAPGEN_FRAMEWORK = None

def _capgen_framework():
    """The ccpp_framework pieces capgen builds use, imported on first use"""
    global _CAPGEN_FRAMEWORK # pylint: disable=global-statement
    if _CAPGEN_FRAMEWORK is None:
        sys.path.append(_CCPP_FRAMEWORK_DIR)
        sys.path.append(_REG_GEN_DIR)
        try:
            #pylint: disable=import-outside-toplevel
            import ccpp_capgen
            import framework_env
            import metadata_table
            ##XXgoldyXX: See note below about when these imports can be removed
            import ccpp_datafile
            import resolved_var_capgen
            #pylint: enable=import-outside-toplevel
        except ImportError as ierr:
            emsg = "ERROR: Cannot find CCPP-framework routines in '{}'\n{}"
            raise CamAutoGenError(emsg.format(_CCPP_FRAMEWORK_DIR, ierr)) from ierr
        finally:
            sys.path.remove(_CCPP_FRAMEWORK_DIR)
            sys.path.remove(_REG_GEN_DIR)
        # end try
        _CAPGEN_FRAMEWORK = (ccpp_capgen, framework_env, metadata_table,
                             ccpp_datafile, resolved_var_capgen)
    # end if
    return _CAPGEN_FRAMEWORK

def capgen(*args, **kwargs):
    """ccpp_framework's capgen (capgen builds only)"""
    return _capgen_framework()[0].capgen(*args, **kwargs)

def CCPPFrameworkEnv(*args, **kwargs): # pylint: disable=invalid-name
    """ccpp_framework's CCPPFrameworkEnv (capgen builds only)"""
    return _capgen_framework()[1].CCPPFrameworkEnv(*args, **kwargs)

def find_scheme_names(*args, **kwargs):
    """ccpp_framework's find_scheme_names (capgen builds only)"""
    return _capgen_framework()[2].find_scheme_names(*args, **kwargs)

def DatatableReport(*args, **kwargs): # pylint: disable=invalid-name
    """ccpp_framework's DatatableReport (capgen builds only)"""
    return _capgen_framework()[3].DatatableReport(*args, **kwargs)

def datatable_report(*args, **kwargs):
    """ccpp_framework's datatable_report (capgen builds only)"""
    return _capgen_framework()[3].datatable_report(*args, **kwargs)

# Acquire python logger:
_LOGGER = logging.getLogger(__name__)

###############################################################################
def _find_file(filename, search_dirs):
###############################################################################
    """
    Find file <filename> in the list of search directories, <search_dirs>.
    Return the first match (full path, match dir) or None.

    doctests:

    1.  Check that the function can find a file correctly:
    >>> _find_file("README.md", [_CAM_ROOT_DIR]) == \
                   os.path.join(_CAM_ROOT_DIR, "README.md")
    True

    2.  Check that the function returns None if it can't find a file:
    >>> _find_file("banana", [_CAM_ROOT_DIR]) is None
    True

    """
    match_file = None
    for sdir in search_dirs:
        test_path = os.path.join(sdir, filename)
        if os.path.exists(test_path):
            match_file = test_path
            break
        # End if
    # End for
    return match_file

###############################################################################
def _update_file(filename, source_path, bld_dir):
###############################################################################
    """
    If <filename> does not exist in <bld_dir>, copy <source_path>
    into <bld_dir>.
    If the file in <source_path> is different than <bld_dir>/<filename>,
    overwrite it with <source_path>.
    Take no action if the file in <source_path> is the same as
    <bld_dir>/<filename>.
    """
    test_path = os.path.join(bld_dir, filename)
    if os.path.exists(test_path):
        if not filecmp.cmp(source_path, test_path, shallow=True):
            os.remove(test_path)
            shutil.copy2(source_path, bld_dir)
        # End if
    else:
        shutil.copy2(source_path, bld_dir)
    # End if

###############################################################################
def _find_scheme_source(source_dirs, metadata_file_name):
###############################################################################
    """
    Given a metadata file name (without the '.meta' extension),
    find the associated Fortran file, and an optional associated
    XML namelist definition file by searching through the relavant
    source code directories.

    Log a warning if no Fortran file exists and return None.
    Otherwise return two values, the Fortran file pathname and the
    XML file pathname (if found, otherwise, None).

    doctests:

    1.  Check that the function can correctly find source and namelist files:
    >>> _find_scheme_source([os.path.join(_CAM_ROOT_DIR, "test", "unit", "python", "sample_files", \
                            "autogen_files")], "two_scheme_banana") # doctest: +ELLIPSIS
    ('...two_scheme_banana.F90', '...two_scheme_banana_namelist.xml')

    2.  Check that the function can correctly find a source file (but no namelist):
    >>> _find_scheme_source([_REG_GEN_DIR], "ref_pres") # doctest: +ELLIPSIS
    ('...ref_pres.F90', None)

    3.  Check that the function correctly returns None if no files are found:
    >>> _find_scheme_source([_REG_GEN_DIR], "kumquat")
    (None, None)

    """

    # Set fortran extensions:
    fortran_extensions = ['.F90', '.F', '.f', '.f90']

    # Initialize return variable:
    source_file = None
    xml_file = None

    # Loop over fortran extensions:
    for ext in fortran_extensions:

        # Break loop if source file is found:
        if source_file:
            break

        # Generate possible source file name:
        test_file = metadata_file_name + ext

        # Search through all physics source directories,
        # starting with SourceMods:
        for direc in source_dirs:

            # Break loop if source file is found:
            if source_file:
                break

            # Loop over all files in all relevant
            # sub-directories:
            for root, _, files in os.walk(direc):

                # Break loop if source file is found:
                if source_file:
                    break

                for fname in files:
                    # If file name matches what is expected, then
                    # set it as the associated source file name:
                    if fname == test_file:
                        source_file = os.path.join(root, test_file)
                        break
                    # End if
                # End for
            # End for
        # End for
    # End for
    # Look for an associated XML file
    test_file = metadata_file_name + "_namelist.xml"

    # Search through all physics source directories,
    # starting with SourceMods:
    for direc in source_dirs:

        # Break loop if source file is found:
        if xml_file:
            break

        # Loop over all files in all relevant
        # sub-directories:
        for root, _, files in os.walk(direc):

            # Break loop if source file is found:
            if xml_file:
                break

            for fname in files:
                # If file name matches what is expected, then
                # set it as the associated source file name:
                if fname == test_file:
                    xml_file = os.path.join(root, test_file)
                    break
                # End if
            # End for
        # End for

    return source_file, xml_file

###############################################################################
def _find_schemes_in_sdf(suite_part):
###############################################################################
    """
    Parse the suite, <suite_part>, and find all of the scheme names
    called by the suite.
    NB: This function is recursive as schemes may be nested inside other
        suite objects (e.g., group, subcycle)
    """
    scheme_list = [] # Attempt to retain ordering
    for section in suite_part:
        item_type = section.tag.lower()
        if item_type == 'scheme':
            scheme_name = section.text
            if scheme_name and (scheme_name not in scheme_list):
                scheme_list.append(scheme_name)
            # End if
        else:
            for sub_section in section:
                if sub_section.tag.lower() == 'scheme':
                    scheme_name = sub_section.text
                    if scheme_name and (scheme_name not in scheme_list):
                        scheme_list.append(scheme_name)
                    # End if
                else:
                    sub_schemes = _find_schemes_in_sdf(sub_section)
                    for sscheme in sub_schemes:
                        if sscheme not in scheme_list:
                            scheme_list.append(sscheme)
                        # End if
                    # End for
                # End if
            # End for
        # End if
    # End for
    return scheme_list

###############################################################################
def _find_suite_file(suite_name, search_dirs):
###############################################################################
    """
    Find the definition file for physics suite <suite_name>, searching
    <search_dirs> in order: a Python suite (suite_<suite_name>.py, which
    requires CCPP_GENERATOR=xdsl_ccpp) or an SDF (suite_<suite_name>.xml).
    Within one directory a Python suite takes precedence.
    Return the full path of the first match, or None.

    doctests:

    1.  Check that the function returns None if it can't find a suite:
    >>> _find_suite_file("banana", [_CAM_ROOT_DIR]) is None
    True

    """
    for sdir in search_dirs:
        for suffix in (".py", ".xml"):
            test_path = os.path.join(sdir, f"suite_{suite_name}{suffix}")
            if os.path.exists(test_path):
                return test_path
            # End if
        # End for
    # End for
    return None

###############################################################################
def _python_suite_inputs(suite_path, library_dir=None):
###############################################################################
    """
    Return the Python suite <suite_path> followed by the other Python modules
    beside it and in subdirectories below it, and those under <library_dir>
    (suites-py: the categories, parameterizations and packages suites
    import), all of which are inputs whose changes require regenerating the
    CCPP caps.  Other suites (suite_*.py) are not inputs.
    """
    dirs = [os.path.dirname(os.path.abspath(suite_path))]
    if library_dir:
        dirs.append(os.path.abspath(library_dir))
    # End if
    helpers = sorted({path for sdir in dirs
                      for path in glob.glob(os.path.join(sdir, "**", "*.py"),
                                            recursive=True)
                      if not os.path.basename(path).startswith("suite_")})
    return [suite_path] + helpers

###############################################################################
def _python_suite_env(library_dir):
###############################################################################
    """
    Return the environment for running a Python suite: this process's, with
    <library_dir> (suites-py) first on PYTHONPATH, so that a suite outside
    it (e.g. in test/test_suites-py) can import its modules.
    """
    env = dict(os.environ)
    env["PYTHONPATH"] = os.pathsep.join(path for path in
                                        (library_dir, env.get("PYTHONPATH")) if path)
    return env

###############################################################################
def _resolve_xdsl_python(genccpp_dir, case_python=""):
###############################################################################
    """
    Return the Python interpreter used to run xdsl_ccpp: $XDSL_CCPP_PYTHON,
    else <case_python> (the case's XDSL_CCPP_PYTHON, in env_build.xml),
    else the value cached in <genccpp_dir> by the last cap generation, else
    the interpreter running this script. Raise CamAutoGenError if that
    interpreter cannot import xdsl_ccpp, naming where the value came from,
    rather than failing later inside the cap generation.
    """
    xdsl_python_cache = os.path.join(genccpp_dir, ".xdsl_ccpp_python")
    xdsl_python = os.environ.get("XDSL_CCPP_PYTHON", "")
    source = "the XDSL_CCPP_PYTHON environment variable"
    if not xdsl_python and case_python:
        xdsl_python = case_python
        source = "the case's XDSL_CCPP_PYTHON (env_build.xml)"
    # End if
    if not xdsl_python and os.path.isfile(xdsl_python_cache):
        with open(xdsl_python_cache) as cache_file:
            xdsl_python = cache_file.read().strip()
        # End with
        source = f"the cache file {xdsl_python_cache}"
    # End if
    if not xdsl_python:
        xdsl_python = sys.executable
        source = "the Python running the build (XDSL_CCPP_PYTHON is not set)"
    # End if
    probe = ("import importlib.util, sys; "
             "sys.exit(importlib.util.find_spec('xdsl_ccpp') is None)")
    try:
        found = subprocess.run([xdsl_python, "-c", probe],
                               check=False, capture_output=True).returncode == 0
    except OSError:
        found = False
    # End try
    if not found:
        raise CamAutoGenError(
            f"ERROR: CCPP_GENERATOR=xdsl_ccpp, but the Python interpreter "
            f"'{xdsl_python}' (from {source}) cannot import xdsl_ccpp. Set "
            f"the case's XDSL_CCPP_PYTHON to a Python with xdsl_ccpp "
            f"installed, e.g. "
            f"./xmlchange XDSL_CCPP_PYTHON=/path/to/venv/bin/python")
    # End if
    return xdsl_python

# One scheme call in a Python suite's IR, e.g.
#   "ccpp.scheme"() <{scheme_name = "rrtmgp_pre"}> : () -> ()
_PY_SUITE_SCHEME_RE = re.compile(r'"ccpp\.scheme"\(\)\s*<\{scheme_name = "(\w+)"')

###############################################################################
def _find_schemes_in_py_suite(suite_path, python_exe, library_dir=None):
###############################################################################
    """
    Run the Python suite <suite_path> with <python_exe> (an interpreter that
    can import xdsl_ccpp), with <library_dir> on its import path (see
    _python_suite_env), and return the names of the schemes it calls, in
    call order without duplicates: the Python-suite counterpart of
    _find_schemes_in_sdf. The suite names its schemes without their
    metadata, so this needs no scheme files; the names are read from the
    suite IR it prints.
    """
    result = subprocess.run([python_exe, suite_path, "--legacy-mode"],
                            capture_output=True, text=True, check=False,
                            env=_python_suite_env(library_dir))
    if result.returncode != 0:
        emsg = "ERROR: Unable to run Python suite '{}':\n{}"
        raise CamAutoGenError(emsg.format(suite_path, result.stderr))
    # End if
    scheme_list = []
    for line in result.stdout.splitlines():
        match = _PY_SUITE_SCHEME_RE.search(line)
        if match and (match.group(1) not in scheme_list):
            scheme_list.append(match.group(1))
        # End if
    # End for
    return scheme_list

###############################################################################
def _find_metadata_files(source_dirs, scheme_finder):
###############################################################################
    """
    Find all the metadata files (with associated Fortran source) in
    <source_dirs>. Only include the first file with a given name.
    Return a dictionary with keys of scheme names and values a tuple of the
    metadata file containing that key scheme name, the associated Fortran
    file, and an associated XML namelist definition file (or None if no
    XML file is found).
    <scheme_finder> is a function for finding schemes in a metadata file.
    """

    meta_files = {}
    missing_source_files = []
    bad_xml_sources = []

    for direc in source_dirs:
        for root, _, files in os.walk(direc):
            if '.git' not in root:
                for file in sorted([x for x in files if x[-5:] == '.meta']):
                    if file not in meta_files:
                        path = os.path.join(root, file)
                        # Check for Fortran source
                        base_name = os.path.splitext(file)[0]
                        source_file, xml_file = _find_scheme_source(source_dirs,
                                                                    base_name)
                        if source_file:
                            # Find all the schemes in the file
                            schemes = scheme_finder(path)
                            if (len(schemes) > 1) and xml_file:
                                bad_xml_sources.append(xml_file)
                            # end if
                            for scheme in schemes:
                                if scheme not in meta_files:
                                    meta_files[scheme] = (path, source_file,
                                                          xml_file)
                            # End for
                        else:
                            # Add meta file to list of files
                            # with missing source files:
                            missing_source_files.append(path)
                        # End if
                    # End if
                # End for
            # End if
        # End for
    # End for

    # Raise exception if source files are missing:
    emsg = ""
    if missing_source_files:
        ess = "s" if (len(missing_source_files) > 1) else ""
        emsg += "ERROR: No Fortran files were found for the following "      \
                f"meta file{ess}:\n"
        emsg += "\n".join(sorted(missing_source_files))
    # end if
    if bad_xml_sources:
        if len(bad_xml_sources) > 1:
            emsg += "ERROR: These XML files were associated with more than " \
                    "one scheme\n"
        else:
            emsg += "ERROR: This XML file was associated with more than " \
                    "one scheme\n"
        # end if
        emsg += "\n".join(bad_xml_sources)
    # end if
    if emsg:
        raise CamAutoGenError(emsg)
    # end if

    # Return meta_files dictionary:
    return meta_files

###############################################################################
def _update_genccpp_dir(utility_files, genccpp_dir):
###############################################################################
    """
    Copy any non-generated source code into <genccpp_dir>.
    Non-generated source code is any <utility_files> that are not
      auto-generated.
    Copy is only performed if correct code is not already present in
      <genccpp_dir>.
    XXgoldyXX: This is a temporary fix; this routine should go away when
    all the source code can be compiled (currently, there are several files
    in the source code directory which cannot be compiled by CAM).
    """
    for ufile in utility_files:
        ufdir, uname = os.path.split(ufile)
        if ufdir != genccpp_dir:
            # First, check to see if file exists in <genccpp_dir>
            gfile = os.path.join(genccpp_dir, uname)
            docopy = (not os.path.exists(gfile)) or (not filecmp.cmp(ufile,
                                                                     gfile))
            if docopy:
                _ = shutil.copy2(ufile, gfile)
            # end if
        # end if
    # end for

###############################################################################
def _set_rrtmgp_dependencies(dependency_files, gpu_flag, rrtmgp_kernels="auto"):
###############################################################################
    """
    Modify the list of files that physics schemes depend on
    (as provided by the CCPP) so that the correct RRTMGP
    dependencies exist for either CPUs or GPUs.

    This function returns a modified list with either the
    CPU or GPU RRTMGP dependencies, but not both.

    <rrtmgp_kernels> (case variable RRTMGP_KERNELS): "auto" picks the GPU
    ("accel") kernels for a GPU build and the CPU kernels otherwise; "accel"
    picks the GPU kernels for a CPU build too, so CPU and GPU builds run the
    same algorithm (CPU/GPU bit-for-bit verification).

    >>> in_files = ['/some/path/file.F90','/some/rte-kernels/rrtmgp.F90', \
                    '/some/rte-kernels/accel/rrtmgp.F90', \
                    '/some/rte-kernels/mo_rte_solver_kernels.F90', \
                    '/some/rte-kernels/accel/mo_rte_solver_kernels.F90', \
                    '/some/other/path/file.F90', \
                    '/other/rrtmgp-kernels/mo_gas_optics_rrtmgp_kernels.F90', \
                    '/other/rrtmgp-kernels/accel/mo_gas_optics_rrtmgp_kernels.F90', ]
    >>> _set_rrtmgp_dependencies(in_files, False)
    ['/some/path/file.F90', '/some/rte-kernels/rrtmgp.F90', \
'/some/rte-kernels/accel/rrtmgp.F90', '/some/rte-kernels/mo_rte_solver_kernels.F90', \
'/some/other/path/file.F90', '/other/rrtmgp-kernels/mo_gas_optics_rrtmgp_kernels.F90']

    >>> _set_rrtmgp_dependencies(in_files, True)
    ['/some/path/file.F90', '/some/rte-kernels/rrtmgp.F90', \
'/some/rte-kernels/accel/rrtmgp.F90', \
'/some/rte-kernels/accel/mo_rte_solver_kernels.F90', '/some/other/path/file.F90', \
'/other/rrtmgp-kernels/accel/mo_gas_optics_rrtmgp_kernels.F90']

    >>> _set_rrtmgp_dependencies(in_files, False, "accel")
    ['/some/path/file.F90', '/some/rte-kernels/rrtmgp.F90', \
'/some/rte-kernels/accel/rrtmgp.F90', \
'/some/rte-kernels/accel/mo_rte_solver_kernels.F90', '/some/other/path/file.F90', \
'/other/rrtmgp-kernels/accel/mo_gas_optics_rrtmgp_kernels.F90']
    """

    # Create new list of CCPP-dependent files:
    new_dependency_files = []

    # List of directory strings that indicate
    # RRTMGP dependencies:
    rrtmgp_subdirs = ['rte-kernels', 'rrtmgp-kernels']

    # List of RRTMGP files that differ between CPUs and GPUs:
    rrtmgp_files = ['mo_rte_solver_kernels.F90',
                    'mo_optical_props_kernels.F90',
                    'mo_gas_optics_rrtmgp_kernels.F90']


    # The GPU ("accel") kernels for a GPU build, or for any build when
    # RRTMGP_KERNELS=accel (same algorithm on CPU and GPU):
    use_accel = gpu_flag or rrtmgp_kernels == "accel"

    for file_path in dependency_files:
        if any(subdir in file_path for subdir in rrtmgp_subdirs):
            if any(rfile in file_path for rfile in rrtmgp_files):
                if (use_accel and 'accel' in file_path):
                    #If GPU kernels are wanted and is "accelerated", include it:
                    new_dependency_files.append(file_path)
                elif (not use_accel and 'accel' not in file_path):
                    #If CPU kernels are wanted and not "accelerated", include it:
                    new_dependency_files.append(file_path)
            else:
                #Not a hardware-dependent file, so include it:
                new_dependency_files.append(file_path)
        else:
            #Not an RRTMGP file, so include it:
            new_dependency_files.append(file_path)

    # Return newly-modified dependency files:
    return new_dependency_files

###############################################################################
def generate_registry(data_search, build_cache, atm_root, bldroot,
                      source_mods_dir, dycore, gen_fort_indent,
                      ccpp_generator="capgen", xdsl_python=""):
###############################################################################
    """
    Generate the CAM data source and metadata from the registry,
    if required (new case or changes to registry source(s) or script).
    <ccpp_generator> ('capgen' or 'xdsl_ccpp') selects the reader of the
    host metadata files; an xdsl_ccpp build reads them with xdsl_ccpp
    (<xdsl_python> is the case's XDSL_CCPP_PYTHON). Both readers give the
    same registry output, so the build cache does not record the reader.
    """

    # Find the registry file. Try SourceMods first.
    registry_file = _find_file("registry.xml", data_search)
    if not registry_file:
        emsg = "ERROR: Unable to find CAM registry, registry.xml, in [{}]"
        raise CamAutoGenError(emsg.format(', '.join(data_search)))
    # end if
    registry_files = [registry_file]
    genreg_dir = os.path.join(bldroot, "cam_registry")
    # Create empty registry file objects list:
    reg_files_list = []
    # Figure out if we need to generate new data source and metadata files
    gen_reg_file = os.path.join(_REG_GEN_DIR, "generate_registry_data.py")
    if os.path.exists(genreg_dir):
        do_gen_registry = build_cache.registry_mismatch(gen_reg_file,
                                                        registry_files,
                                                        dycore)
    else:
        os.makedirs(genreg_dir)
        do_gen_registry = True
    # End if
    if do_gen_registry:
        if ccpp_generator == "xdsl_ccpp":
            _make_xdsl_ccpp_importable(bldroot, xdsl_python)
        # end if
        for reg_file in registry_files:
            retvals = gen_registry(reg_file, dycore, genreg_dir,
                                   gen_fort_indent, source_mods_dir, atm_root,
                                   logger=_LOGGER, schema_paths=data_search,
                                   error_on_no_validate=True,
                                   ccpp_generator=ccpp_generator)
            retcode, reg_file_list, ic_names, registry_constituents, restart_vars, vars_init_value = retvals
            # Raise error if gen_registry failed:
            if retcode != 0:
                emsg = "ERROR:Unable to generate CAM data structures from {}, err = {}"
                raise CamAutoGenError(emsg.format(reg_file, retcode))
            # end if

            # Add files to list:
            reg_files_list += reg_file_list
        # End for

        # Save build details in the build cache,
        # removing any duplicate metadata entries
        # created by the registry generator:
        reg_file_paths = list(dict.fromkeys(
            x.file_path for x in reg_file_list if x.file_path))
        build_cache.update_registry(gen_reg_file, registry_files, dycore,
                                    reg_file_paths, ic_names, registry_constituents, restart_vars, vars_init_value)
    else:
        # If we did not run the registry generator, retrieve info from cache
        reg_file_paths = build_cache.reg_file_list()
        ic_names = build_cache.ic_names()
        registry_constituents = build_cache.constituents()
        restart_vars = build_cache.restart_vars()
        vars_init_value = build_cache.vars_init_value()
    # End if

    return genreg_dir, do_gen_registry, reg_file_paths, ic_names, registry_constituents, restart_vars, vars_init_value

###############################################################################
def _xdsl_capture_settings(genccpp_dir, case_values=None):
###############################################################################
    """
    The scheme I/O capture settings of an xdsl_ccpp build:
    (scheme_spec, driver_dir), each "" when unset. Each comes from its
    environment variable (XDSL_CCPP_CAPTURE_SCHEME,
    XDSL_CCPP_CAPTURE_TEST_DRIVER_DIR), else from the case variable of
    the same name (env_build.xml; <case_values> is their pair of values,
    None for a case created before those variables existed), else --
    only for such an older case -- from its cache file in genccpp_dir.
    In a case that has the variables they are the whole configuration:
    an empty value means no capture, whatever an old cache file says,
    and a clean build directory loses nothing. The cache files are
    still written (by the caller) for older cases, where a value
    exported in an interactive shell before case.submit does not
    reliably reach the PBS batch job. scheme_spec is a SCHEME[:PHASE]
    entry or the path of a file listing them, one per line; a relative
    file path is made absolute against the current directory.
    """
    values = []
    if case_values is None:
        case_values = (None, None)
    # end if
    for (env_var, cache_name), case_value in zip((
            ("XDSL_CCPP_CAPTURE_SCHEME", ".xdsl_ccpp_capture_scheme"),
            ("XDSL_CCPP_CAPTURE_TEST_DRIVER_DIR",
             ".xdsl_ccpp_capture_test_driver_dir")), case_values):
        value = os.environ.get(env_var, "")
        if not value and case_value is not None:
            values.append(case_value.strip())
            continue
        # end if
        cache_file = os.path.join(genccpp_dir, cache_name)
        if not value and os.path.isfile(cache_file):
            with open(cache_file) as cfile:
                value = cfile.read().strip()
            # end with
        # end if
        values.append(value)
    # end for
    scheme_spec, driver_dir = values
    if scheme_spec and os.path.isfile(scheme_spec):
        scheme_spec = os.path.abspath(scheme_spec)
    # end if
    return scheme_spec, driver_dir

###############################################################################
def _xdsl_capture_ranks(value, ntasks=None):
###############################################################################
    """
    The --capture-ranks value for the case's XDSL_CCPP_CAPTURE_RANKS
    <value>: "" (rank 0 only: no option) when empty, every rank
    "0-<ntasks - 1>" for "all" (<ntasks>: NTASKS_ATM), else <value> as
    given (xdsl_ccpp checks it).
    """
    value = (value or "").strip()
    if value.lower() != "all":
        return value
    # end if
    if not ntasks or int(ntasks) < 1:
        raise CamAutoGenError("ERROR: XDSL_CCPP_CAPTURE_RANKS=all needs NTASKS_ATM "
                              f"(got '{ntasks}')")
    # end if
    return f"0-{int(ntasks) - 1}"

###############################################################################
def _xdsl_capture_fingerprint(scheme_spec, driver_dir, case_name, ranks=""):
###############################################################################
    """
    A short hash of everything that shapes the capture code (the scheme
    entry or the contents of a scheme list file, the driver directory, the
    case name and the captured ranks), so the build cache regenerates when
    any of it changes.
    """
    digest = hashlib.sha1()
    digest.update(f"{scheme_spec}\n{driver_dir}\n{case_name}\n{ranks}\n".encode())
    if os.path.isfile(scheme_spec):
        with open(scheme_spec, "rb") as sfile:
            digest.update(sfile.read())
        # end with
    # end if
    return digest.hexdigest()[:12]

###############################################################################
# Compile flags for the xdsl_ccpp capture replay build: the flags this build
# compiled each Fortran source with, written to capture_compile_flags.txt in
# the capture driver directory (format: xdsl_ccpp.tools.capture_cmake). A
# replay matches the captured run bit for bit only when it compiles every
# file the same way. The replay build sets these itself, so they are left
# out: include and module directories, preprocessor definitions, the output
# file and the accelerator flags (CPU or GPU replay).
_CAPTURE_FLAGS_FILE = "capture_compile_flags.txt"
_CAPTURE_FLAGS_RECORD = ".xdsl_ccpp_compile_flags"
_FORTRAN_SUFFIXES = (".F90", ".f90", ".F", ".f")
_DROP_FLAG_WITH_VALUE = frozenset({"-o", "-I", "-module", "-J", "-D", "-U"})
_DROP_FLAG_PREFIXES = ("-I", "-J", "-D", "-U", "-acc=", "-gpu=")
_DROP_FLAGS = frozenset({"-c", "-acc", "-noacc", "-mp=gpu"})

###############################################################################
def _compile_command_flags(line, keep_defines=False):
###############################################################################
    """
    (source file name, flags) of a Fortran compile command in make's
    output, or None when <line> is not one. With <keep_defines>, -D
    definitions are kept (as -DNAME[=VALUE]): library sources need them,
    since the replay build only sets the definitions of the atm sources
    (e.g. shr_spfn_mod.F90 picks its erfc with -DCPRPGI).
    """
    try:
        tokens = shlex.split(line)
    except ValueError:
        return None
    # end try
    if "-c" not in tokens:
        return None
    # end if
    sources = [tok for tok in tokens[1:]
               if tok.endswith(_FORTRAN_SUFFIXES) and not tok.startswith("-")]
    if len(sources) != 1:
        return None
    # end if
    flags = []
    skip_value = False
    define_value = False
    for tok in tokens[1:]:
        if skip_value:
            skip_value = False
        elif define_value:
            define_value = False
            flags.append("-D" + tok)
        elif keep_defines and tok == "-D":
            define_value = True
        elif keep_defines and tok.startswith("-D"):
            flags.append(tok)
        elif tok in _DROP_FLAG_WITH_VALUE:
            skip_value = True
        elif not (tok == sources[0] or tok in _DROP_FLAGS
                  or tok.startswith(_DROP_FLAG_PREFIXES)):
            flags.append(tok)
        # end if
    # end for
    return os.path.basename(sources[0]), flags

###############################################################################
def write_capture_compile_flags(make_output, genccpp_dir, driver_dir,
                                library_outputs=()):
###############################################################################
    """
    After a successful atm build with scheme I/O capture: record the flags
    of the Fortran compile commands in <make_output> (merged into the
    record in <genccpp_dir>, since an incremental build compiles only some
    files) and write the record as <driver_dir>/capture_compile_flags.txt,
    with the most common flags as the default ("*") line.
    <library_outputs>: build logs of libraries the schemes call (e.g. the
    csm_share build, whose shr_spfn_mod.F90 gets -O3 -fastsse and picks its
    erfc with -DCPRPGI). Their sources are added to the written file with
    their own flags, -D definitions included; atm
    sources and the default keep the atm build's flags, and the library
    flags are not kept in the record (the caller passes the logs each time).
    Returns the path written, or None when no compile flags are known.
    """
    record_path = os.path.join(genccpp_dir, _CAPTURE_FLAGS_RECORD)
    record = {}
    if os.path.isfile(record_path):
        with open(record_path, encoding='utf-8') as rfile:
            for line in rfile:
                words = line.split()
                if words and not words[0].startswith("#"):
                    record[words[0]] = words[1:]
                # end if
            # end for
        # end with
    # end if
    for line in make_output.splitlines():
        parsed = _compile_command_flags(line)
        if parsed is not None:
            record[parsed[0]] = parsed[1]
        # end if
    # end for
    record.pop("*", None)
    if not record:
        return None
    # end if
    counts = {}
    for flags in record.values():
        counts[tuple(flags)] = counts.get(tuple(flags), 0) + 1
    # end for
    default = max(counts, key=counts.get)
    header = ["# Written by CAM-SIMA's buildlib: the flags each Fortran source was",
              "# compiled with in this case (* for the others), for the xdsl_ccpp",
              "# capture replay build.",
              " ".join(["*"] + list(default))]
    record_text = "\n".join(header + [" ".join([name] + record[name])
                                      for name in sorted(record)]) + "\n"
    with open(record_path, "w", encoding='utf-8') as rfile:
        rfile.write(record_text)
    # end with
    written = dict(record)
    for lib_output in library_outputs:
        for line in lib_output.splitlines():
            parsed = _compile_command_flags(line, keep_defines=True)
            if parsed is not None:
                written.setdefault(parsed[0], parsed[1])
            # end if
        # end for
    # end for
    text = "\n".join(header + [" ".join([name] + written[name])
                               for name in sorted(written)]) + "\n"
    out_path = os.path.join(driver_dir, _CAPTURE_FLAGS_FILE)
    with open(out_path, "w", encoding='utf-8') as ofile:
        ofile.write(text)
    # end with
    return out_path

###############################################################################
def generate_physics_suites(build_cache, preproc_defs, host_name,
                            phys_suites_str, atm_root, bldroot,
                            reg_dir, reg_files, source_mods_dir,
                            gpu_flag, force, ccpp_generator="capgen",
                            package_caps=False, suite_dir="", jobs=1,
                            case_name="", xdsl_python="",
                            capture_case_values=None, rrtmgp_kernels="auto",
                            capture_ranks="", gpu_debug_sync=False,
                            cap_directives=True):
###############################################################################
    """
    Generate the source for the configured physics suites,
    if required (new case or changes to suite source(s) or metadata).
    Return several values:
       - A list of directories with generated code (to be added to Filepath)
       - A flag set to True if the CCPP framework was run
       - The pathname of the CCPP Framework database
       - A list of CCPP namelist groups to add to atm_in

    <ccpp_generator> is 'capgen' (default) or 'xdsl_ccpp'; the fifth
    return value's type depends on it (CCPPDatabaseObj vs. a JSON path),
    so callers must pass <ccpp_generator> through rather than infer it.

    <package_caps> (xdsl_ccpp only) passes --package-caps: one Fortran
    module per package of a Python suite. It is recorded with the generator
    in the build cache, so changing it regenerates the caps.

    <suite_dir> (CCPP_SUITE_DIR), when set, is the only directory searched
    for the suite definitions -- relative to src/physics/ncar_ccpp, or
    absolute (e.g. 'suites-py' for the Python suites, 'test/test_suites-py'
    for the Python test suites). Empty: SourceMods, then suites, then
    test/test_suites. A Python suite can import the modules in suites-py
    wherever it is.

    <jobs> (xdsl_ccpp only; the case's GMAKE_J) is passed as --jobs: the
    number of processes xdsl_ccpp uses to check the schemes' Fortran
    against their metadata, most of its run time. It does not change the
    generated caps, so it is not recorded in the build cache.

    <case_name> (xdsl_ccpp scheme I/O capture only; the case's CASE) is
    passed as --capture-label when a capture is configured: it is written
    into every capture file and names the data directory under the test
    driver directory.

    <xdsl_python> (xdsl_ccpp only; the case's XDSL_CCPP_PYTHON) is the
    interpreter with xdsl_ccpp installed; see _resolve_xdsl_python.

    <capture_case_values> (xdsl_ccpp only) is the case's
    (XDSL_CCPP_CAPTURE_SCHEME, XDSL_CCPP_CAPTURE_TEST_DRIVER_DIR), or None
    for a case without those variables; see _xdsl_capture_settings.

    <capture_ranks> (xdsl_ccpp capture only) is the --capture-ranks value,
    "" for rank 0 only; see _xdsl_capture_ranks.

    <gpu_debug_sync> (xdsl_ccpp GPU builds only; the case's
    XDSL_CCPP_GPU_DEBUG_SYNC) passes --gpu-debug-sync: an `update self`
    after every scheme call that writes a device variable, so the host
    copies stay current for debuggers. Recorded in the build cache, so
    changing it regenerates the caps.

    <cap_directives> (xdsl_ccpp GPU builds only; the case's
    XDSL_CCPP_CAP_DIRECTIVES) False drops --directive acc: caps without
    OpenACC directives, the schemes keep theirs (experiments only).
    Recorded in the build cache, so changing it regenerates the caps.
    """
    if package_caps and ccpp_generator != "xdsl_ccpp":
        raise CamAutoGenError("ERROR: CCPP_PACKAGE_CAPS=TRUE requires "
                              f"CCPP_GENERATOR=xdsl_ccpp (got '{ccpp_generator}')")
    # end if
    cache_generator = ccpp_generator + ("+package_caps" if package_caps else "")
    # Debug syncs only exist in xdsl_ccpp GPU caps; elsewhere the flag is moot.
    gpu_debug_sync = bool(gpu_debug_sync and gpu_flag
                          and ccpp_generator == "xdsl_ccpp")
    if gpu_debug_sync:
        cache_generator += "+gpu_debug_sync"
    # end if
    # Caps without directives: only an xdsl_ccpp GPU build has any to drop.
    cap_directives = bool(cap_directives or not gpu_flag
                          or ccpp_generator != "xdsl_ccpp")
    if not cap_directives:
        cache_generator += "+no_cap_directives"
    # end if
    # Scheme I/O capture (xdsl_ccpp only, opt-in): part of the cached
    # generator, so a changed capture configuration regenerates the caps.
    capture_scheme, capture_driver_dir = "", ""
    if ccpp_generator == "xdsl_ccpp":
        capture_scheme, capture_driver_dir = _xdsl_capture_settings(
            os.path.join(bldroot, "ccpp"), capture_case_values)
        if capture_scheme:
            cache_generator += "+capture:" + _xdsl_capture_fingerprint(
                capture_scheme, capture_driver_dir, case_name, capture_ranks)
        # end if
    # end if

    # Physics source gets copied into blddir
    physics_blddir = os.path.join(bldroot, "ccpp_physics")
    if not os.path.exists(physics_blddir):
        os.makedirs(physics_blddir)
    # End if
    # Set top-level CCPP physics directory
    atm_phys_top_dir = os.path.join(atm_root, "src", "physics", "ncar_ccpp")
    # Collect all possible Suite Definition File (SDF) locations
    atm_suites_path      = os.path.join(atm_phys_top_dir, "suites")
    atm_test_suites_path = os.path.join(atm_phys_top_dir, "test", "test_suites")
    py_suite_library     = os.path.join(atm_phys_top_dir, "suites-py")
    suite_search         = [source_mods_dir, atm_suites_path, atm_test_suites_path]
    if suite_dir:
        suite_search = [os.path.join(atm_phys_top_dir, suite_dir)]
        if not os.path.isdir(suite_search[0]):
            raise CamAutoGenError(f"ERROR: CCPP_SUITE_DIR '{suite_dir}' is not a "
                                  f"directory ({suite_search[0]})")
        # end if
    # end if
    # Find all scheme metadata files, organized by scheme name
    atm_schemes_path = os.path.join(atm_phys_top_dir, "schemes")
    atm_test_schemes_path = os.path.join(atm_phys_top_dir, "test", "test_schemes")
    source_search    = [source_mods_dir, atm_schemes_path, atm_test_schemes_path]
    if ccpp_generator == "xdsl_ccpp":
        # Every table name in each .meta, as find_scheme_names gives them
        scheme_finder = _xdsl_ccpp_py_api(bldroot, xdsl_python).metadata_table_names
    else:
        scheme_finder = find_scheme_names
    # end if
    all_scheme_files = _find_metadata_files(source_search, scheme_finder)

    genccpp_dir = os.path.join(bldroot, "ccpp")

    # Find the suite files (SDFs, or a Python suite) specified for this build
    sdfs = []
    py_suite = None    # A Python suite script, if this build uses one
    suite_inputs = []  # Suite files plus Python suite helper modules
    scheme_files = []
    scheme_names = set()
    xml_files = {} # key is scheme, value is xml file path
    for sdf in phys_suites_str.split(';'):
        sdf_path = _find_suite_file(sdf, suite_search)
        if not sdf_path:
            emsg = f"ERROR: Unable to find SDF for suite '{sdf}'"
            raise CamAutoGenError(emsg)
        # End if
        if os.path.dirname(os.path.abspath(sdf_path)) == atm_test_suites_path:
          #Notify user that a test suite is being used
          _LOGGER.info("Using non-standard test suite: %s", sdf)
        # End if
        sdfs.append(sdf_path)
        if sdf_path.endswith(".py"):
            # A Python suite (xdsl_ccpp's Python frontend); its schemes are
            # found by running it.
            if ccpp_generator != "xdsl_ccpp":
                emsg = ("ERROR: Python suite '{}' requires "
                        "CCPP_GENERATOR=xdsl_ccpp (got '{}')")
                raise CamAutoGenError(emsg.format(sdf_path, ccpp_generator))
            # End if
            py_suite = sdf_path
            suite_inputs.extend(_python_suite_inputs(sdf_path, py_suite_library))
            sdf_schemes = _find_schemes_in_py_suite(
                sdf_path, _resolve_xdsl_python(genccpp_dir, xdsl_python),
                py_suite_library)
        else:
            suite_inputs.append(sdf_path)
            # Given an SDF, find all the schemes it calls
            _, suite = read_xml_file(sdf_path)
            sdf_schemes = _find_schemes_in_sdf(suite)
        # End if
        #Add schemes to set of all scheme names:
        scheme_names.update(sdf_schemes)
        # For each scheme, find its metadata file
        for scheme in sdf_schemes:
            if scheme in all_scheme_files:
                scheme_file = all_scheme_files[scheme][0]
                if scheme_file not in scheme_files:
                    scheme_files.append(scheme_file)
                    scheme_src = all_scheme_files[scheme][1]
                    _update_file(os.path.basename(scheme_src),
                                 scheme_src, physics_blddir)
                # End if (else, it is already in the list)
                if all_scheme_files[scheme][2]:
                    xml_files[scheme] = all_scheme_files[scheme][2]
                # end if (else this scheme does not have a namelist def file)
            else:
                emsg = "ERROR: No metadata file found for physics scheme '{}'"
                raise CamAutoGenError(emsg.format(scheme))
            # End if
        # End for
    # End for
    if py_suite and (len(sdfs) > 1):
        # xdsl_ccpp's --py takes a single suite script
        emsg = ("ERROR: A Python suite ('{}') must be the only physics "
                "suite in the build; got {}")
        raise CamAutoGenError(emsg.format(py_suite, ', '.join(sdfs)))
    # End if
    # Figure out if we need to generate new physics code
    kind_phys = ['kind_phys = REAL64']
    kind_types = kind_phys

    # Set location of CCPP "capfiles.txt" file:
    cap_output_file = os.path.join(genccpp_dir, "ccpp_datatable.xml")

    # reg_dir needs to be first as the DDTs are defined there.
    host_files = glob.glob(os.path.join(reg_dir, "*.meta"))

    # Add in files generated from the registry:
    host_files.extend(reg_files)

    # Convert preproc defs to string:
    if preproc_defs:
        preproc_cache_str = ', '.join(preproc_defs)
    else:
        preproc_cache_str = 'UNSET'
    # end if

    # Initialize namelist generation logical:
    do_gen_nl = False

    if os.path.exists(genccpp_dir):
        do_gen_ccpp = force or build_cache.ccpp_mismatch(suite_inputs, scheme_files,
                                                         host_files,
                                                         preproc_cache_str,
                                                         kind_phys,
                                                         cache_generator)
    else:
        os.makedirs(genccpp_dir)
        do_gen_ccpp = True
        do_gen_nl   = True
    # End if

    create_nl_file = os.path.join(_CIME_CONFIG_DIR, "create_readnl_files.py")
    if not do_gen_nl:
        do_gen_nl = force or build_cache.xml_nl_mismatch(create_nl_file,
                                                         xml_files)
    # end if
    if do_gen_nl:
        args = []
        for scheme, xml_file in xml_files.items():
            args.extend(["--namelist-file-arg",
                         f"{scheme}:{xml_file}"])
        # end for
        args.append("--namelist-read-mod")
        args.append("cam_ccpp_scheme_namelists")
        args.append("--namelist-read-subname")
        args.append("cam_read_ccpp_scheme_namelists")
        # print extra info to bldlog if DEBUG is TRUE
        _LOGGER.debug("Calling gen_namelist_files with schemes: %s",
                      ', '.join(xml_files.keys()))
        namelist_obj = gen_namelist_files(args, genccpp_dir, _LOGGER)
        # Save generated namelist groups
        nl_groups = namelist_obj.groups()
        # include generated metadata files
        scheme_nl_meta_files = namelist_obj.meta_files()
        # Finally, make sure the CCPP caps are grenerated
        # (although this may not really be necessary):
        do_gen_ccpp = True

    else:
        # Not running namelist generator, collect metadata files
        # and namelist group names from the build cache
        scheme_nl_meta_files = build_cache.scheme_nl_metadata()
        nl_groups = build_cache.scheme_nl_groups()
    # end if
    # Cache the host files as ccpp_mismatch saw them above, without the
    # namelist meta files: the cache tracks those separately
    # (scheme_nl_meta_files, xml_nl_mismatch), and caching them here made
    # every later ccpp_mismatch call report a change and regenerate.
    cache_host_files = list(host_files)
    #Add the namelist meta files to the host files list
    #if present:
    if scheme_nl_meta_files:
        host_files.extend(scheme_nl_meta_files)
    # end if (no else)

    if do_gen_ccpp:
        # print extra info to bldlog if DEBUG is TRUE
        _LOGGER.debug("Calling %s: ", ccpp_generator)
        _LOGGER.debug("   host files: %s", ", ".join(host_files))
        _LOGGER.debug("   scheme files: %s", ', '.join(scheme_files))
        _LOGGER.debug("   suite definition files: %s", ', '.join(sdfs))
        _LOGGER.debug("   preproc defs: %s", preproc_cache_str)
        _LOGGER.debug("   output directory: '%s'", genccpp_dir)
        _LOGGER.debug("   kind definitions:")
        for kind_type in kind_types:
            name, ktype = [x.strip() for x in kind_type.split('=')]
            _LOGGER.debug("   %s: '%s'", name, ktype)
        # end for

        if ccpp_generator == "xdsl_ccpp":
            # Subprocess, not in-process: ccpp_dsl.py's error paths call
            # sys.exit() directly, which would otherwise kill this build.
            #
            # preproc_defs (CAM_CPPDEFS) -> xdsl_ccpp's --preproc-defs. As
            # for capgen, they only resolve #ifdef blocks in the schemes'
            # Fortran source when xdsl_ccpp checks it against the .meta
            # files; they do not change the generated caps. The check is
            # warn-only for now, pending a full sweep of CAM-SIMA's scheme
            # tree, so this never raises here.
            resolved_vars_json = os.path.join(genccpp_dir, "resolved_vars.json")
            # The interpreter with xdsl_ccpp installed: $XDSL_CCPP_PYTHON,
            # the case's XDSL_CCPP_PYTHON, or the value cached below by the
            # last cap generation (see _resolve_xdsl_python, which stops the
            # build if it cannot import xdsl_ccpp).
            _xdsl_python_cache = os.path.join(genccpp_dir, ".xdsl_ccpp_python")
            _xdsl_python = _resolve_xdsl_python(genccpp_dir, xdsl_python)
            # Persist so run-phase invocations can find it without the env var.
            with open(_xdsl_python_cache, "w") as _f:
                _f.write(_xdsl_python)
            if py_suite:
                suite_args = ["--py", py_suite]
            else:
                suite_args = ["--suites", ",".join(sdfs)]
            # end if
            cmd = [
                _xdsl_python, "-m", "xdsl_ccpp.tools.ccpp_dsl",
                "--host-files", ",".join(host_files),
                "--scheme-files", ",".join(scheme_files),
                *suite_args,
                "--host-name", host_name,
                "-o", genccpp_dir,
                "--tempdir", os.path.join(genccpp_dir, "tmp"),
                "--emit-datatable", cap_output_file,
                "--emit-resolved-vars", resolved_vars_json,
                # CAM-SIMA's .meta files use the legacy horizontal_loop_extent
                # convention.
                "--legacy-mode",
                # One summary line per deprecated standard name; --verbose 2
                # would list every argument using it, by .meta file.
                "--verbose", "1",
                # Generates cam_ccpp_physics_* lifecycle wrappers for phys_comp.F90.
                "--cam-host",
                # The framework Fortran sources (ccpp_constituent_prop_mod
                # etc.) are xdsl_ccpp's own bundled copies, listed in its
                # datatable (capgen-free-build step E).
                # r8 = selected_real_kind(12,100) = REAL64 on all supported compilers.
                "--kind-map", "r8:REAL64",
            ]
            if preproc_defs:
                # Single token: values start with '-D', which argparse would
                # otherwise mistake for a new flag if passed as two args.
                cmd += ["--preproc-defs=" + ",".join(preproc_defs)]
            # end if
            if package_caps:
                cmd += ["--package-caps"]
            # end if
            if jobs > 1:
                cmd += ["--jobs", str(jobs)]
            # end if
            # Opt-in scheme I/O capture (xdsl-ccpp backlog item
            # scheme-io-capture): never on by default, no effect on a
            # normal build. Settings from _xdsl_capture_settings, above;
            # the values used are persisted to their cache files.
            _xdsl_capture_scheme_cache = os.path.join(
                genccpp_dir, ".xdsl_ccpp_capture_scheme")
            _xdsl_capture_scheme = capture_scheme
            _xdsl_capture_driver_dir_cache = os.path.join(
                genccpp_dir, ".xdsl_ccpp_capture_test_driver_dir")
            _xdsl_capture_driver_dir = capture_driver_dir
            if _xdsl_capture_scheme:
                with open(_xdsl_capture_scheme_cache, "w") as _f:
                    _f.write(_xdsl_capture_scheme)
                cmd += ["--capture-scheme", _xdsl_capture_scheme]
                if _xdsl_capture_driver_dir:
                    with open(_xdsl_capture_driver_dir_cache, "w") as _f:
                        _f.write(_xdsl_capture_driver_dir)
                    if not os.path.isdir(_xdsl_capture_driver_dir):
                        os.makedirs(_xdsl_capture_driver_dir)
                    # end if
                    cmd += ["--capture-test-driver-dir", _xdsl_capture_driver_dir]
                    # CESM share code (shr_kind_mod, shr_spfn_mod, ...), and
                    # its random-number library (shr_RandNum_mod, for the
                    # RRTMGP McICA schemes; with C sources and headers), for
                    # the modules the captured schemes use that are not in
                    # the physics repository.
                    for _share_root in (("share", "src"),
                                        ("share", "RandNum", "src"),
                                        ("share", "RandNum", "include")):
                        _share_src = os.path.join(atm_root, *_share_root)
                        if os.path.isdir(_share_src):
                            cmd += ["--capture-source-root", _share_src]
                        # end if
                    # end for
                    # The drivers' CPU build compiles the RRTMGP kernels
                    # this build compiles (_set_rrtmgp_dependencies), so a
                    # CPU replay runs the captured model's algorithm.
                    if gpu_flag or rrtmgp_kernels == "accel":
                        cmd += ["--capture-accel-variants"]
                    # end if
                # end if
                # Capture handlers for derived types the capture cannot
                # record itself (the RTE-RRTMGP objects); xdsl_ccpp-only
                # tooling, so it lives in CAM-SIMA, not the physics repo.
                _ddt_handlers = os.path.join(atm_root, "src", "physics", "capture",
                                             "capture_handlers.txt")
                if os.path.isfile(_ddt_handlers):
                    cmd += ["--capture-ddt-handlers", _ddt_handlers]
                # end if
                if case_name:
                    # Written into every capture file; with a driver
                    # directory, the data goes to <driver dir>/<case_name>.
                    cmd += ["--capture-label", case_name]
                # end if
                if capture_ranks:
                    # The MPI ranks captured (default: rank 0 only).
                    cmd += ["--capture-ranks", capture_ranks]
                # end if
            # end if
            if gpu_flag and cap_directives:
                # OpenACC directives for memory_space=device scheme args.
                cmd += ["--directive", "acc"]
                # cmd += ["--gpu-debug-prints"]  # per-op host/device diagnostic prints
                if gpu_debug_sync:
                    # XDSL_CCPP_GPU_DEBUG_SYNC: host copy updated after
                    # every device write (debugging only).
                    cmd += ["--gpu-debug-sync"]
                # end if
            # end if
            result = subprocess.run(cmd, capture_output=True, text=True,
                                    check=False,
                                    env=_python_suite_env(py_suite_library))
            # Prefix each line so xdsl_ccpp's messages stand out in the build
            # output, and report them once: in the error if generation
            # failed, otherwise in the log.
            xdsl_msgs = "".join(f"xDSL-ccpp: {line}\n"
                                for line in result.stderr.splitlines())
            if result.returncode != 0:
                emsg = "ERROR: xdsl_ccpp cap generation failed:\n{}"
                raise CamAutoGenError(emsg.format(xdsl_msgs))
            # end if
            if xdsl_msgs:
                _LOGGER.info("%s", xdsl_msgs.rstrip("\n"))
            # end if
            capgen_db = resolved_vars_json
        else:
            gen_docfiles = False
            use_error_obj = False
            # generate CCPP caps
            run_env = CCPPFrameworkEnv(_LOGGER, host_files=host_files,
                                       scheme_files=scheme_files, suites=sdfs,
                                       preproc_directives=preproc_defs,
                                       generate_docfiles=gen_docfiles,
                                       host_name=host_name, kind_types=kind_types,
                                       use_error_obj=use_error_obj,
                                       force_overwrite=False,
                                       output_root=genccpp_dir,
                                       ccpp_datafile=cap_output_file)
            capgen_db = capgen(run_env, return_db=True)
        # end if
    else:
        capgen_db = None
    # end if

    # Several SIMA dycores need some of the physics schemes
    # located in the "utilities" CCPP physics directory,
    # even if the actual physics suites don't need them.
    # So go-ahead and copy all of the source code from
    # there to the bld directory:
    if do_gen_ccpp:
        # Set CCPP physics 'utilities' path
        atm_phys_utilities_dir  = os.path.join(atm_schemes_path, "utilities")

        # Check that the directory exists
        if not os.path.isdir(atm_phys_utilities_dir):
            # CAM-SIMA will likely not run without this, so raise an error
            emsg = "ERROR: Unable to find CCPP physics 'utilities' directory:\n"
            emsg += f" {atm_phys_utilities_dir}\n Have you run 'git-fleximod'?"
            raise CamAutoGenError(emsg)
        # end if

        # Copy all 'utilities' source files to the build directory
        atm_phys_utilities_files = glob.glob(os.path.join(atm_phys_utilities_dir, "*.F90"))
        for util_file in atm_phys_utilities_files:
            shutil.copy(util_file, physics_blddir)
        # end for

        # Copy to_be_ccppized utility modules to the build directory,
        # as SIMA cam_constituents depends on them.
        # Note: to_be_ccppized utility modules to be removed once functionality is migrated
        # to SIMA or CCPPized in atmospheric_physics.
        atm_phys_to_be_ccppized_dir = os.path.join(atm_phys_top_dir, "to_be_ccppized")

        # Check that the directory exists
        if not os.path.isdir(atm_phys_to_be_ccppized_dir):
            # CAM-SIMA will likely not run without this, so raise an error
            emsg = "ERROR: Unable to find CCPP physics to_be_ccppized directory:\n"
            emsg += f" {atm_phys_to_be_ccppized_dir}\n Have you run 'git-fleximod'?"
            raise CamAutoGenError(emsg)
        # end if

        # Copy all 'to_be_ccppized' source files to the build directory
        atm_phys_to_be_ccppized_files = glob.glob(os.path.join(atm_phys_to_be_ccppized_dir, "*.F90"))
        for to_be_ccppized_file in atm_phys_to_be_ccppized_files:
           shutil.copy(to_be_ccppized_file, physics_blddir)
        # end for

        # Copy 'phys_utils' modules to the build directory,
        # as SIMA's pio_reader module depends on them.
        # Note: This requirement will likely disappear once
        # the abstract File I/O interface has been moved to the
        # CCPP-framework itself.
        atm_phys_phys_utils_dir = os.path.join(atm_phys_top_dir, "phys_utils")

        # Check that the directory exists
        if not os.path.isdir(atm_phys_phys_utils_dir):
            # CAM-SIMA will likely not run without this, so raise an error
            emsg = "ERROR: Unable to find CCPP physics 'phys_utils' directory:\n"
            emsg += f" {atm_phys_phys_utils_dir}\n Have you run 'git-fleximod'?"
            raise CamAutoGenError(emsg)

        # Copy all 'phys_utils' source files to the build directory
        atm_phys_phys_utils_files = glob.glob(os.path.join(atm_phys_phys_utils_dir, "*.F90"))
        for util_file in atm_phys_phys_utils_files:
            shutil.copy(util_file, physics_blddir)

    # end if (do_gen_ccpp)

    if do_gen_ccpp or do_gen_nl:
        # save build details in the build cache
        build_cache.update_ccpp(suite_inputs, scheme_files, cache_host_files,
                                xml_files, scheme_nl_meta_files, nl_groups,
                                create_nl_file, preproc_cache_str, kind_types,
                                cache_generator)
        if ccpp_generator == "xdsl_ccpp":
            # xdsl_ccpp reads its own datatable (same lists as ccpp_datafile)
            py_api = _xdsl_ccpp_py_api(bldroot, xdsl_python)
            utility_files = py_api.datatable_report(cap_output_file, "utility_files")
            dependency_files = py_api.datatable_report(cap_output_file, "dependencies")
        else:
            request = DatatableReport("utility_files")
            ufiles_str = datatable_report(cap_output_file, request, ";")
            utility_files = [f for f in ufiles_str.split(';') if f]
            request = DatatableReport("dependencies")
            dep_str = datatable_report(cap_output_file, request, ";")
            dependency_files = [f for f in dep_str.split(';') if f]
        # end if
        _update_genccpp_dir(utility_files, genccpp_dir)
        if dependency_files:
            # If using RRTMGP in the physics suite, then modify
            # the provided dependency files list to use the correct
            # CPU or GPU RRTMGP dependencies:
            if any("rrtmgp_" in scheme_name for scheme_name in scheme_names):
                dependency_files = _set_rrtmgp_dependencies(dependency_files,
                                                            gpu_flag,
                                                            rrtmgp_kernels)

            # Copy dependencies files into CCPP build directory
            _update_genccpp_dir(dependency_files, genccpp_dir)
        # end if
    # End if

    return [physics_blddir, genccpp_dir], do_gen_ccpp, cap_output_file,       \
        xml_files.values(), capgen_db, scheme_names

###############################################################################
def _make_xdsl_ccpp_importable(bldroot, xdsl_python):
###############################################################################
    """
    Make xdsl_ccpp importable in this process, for the build steps that use
    it in-process (registry metadata reading, ResolvedVar adapter).
    PBS jobs don't inherit the venv, so if this interpreter cannot import
    it, ask the xdsl_ccpp interpreter (see _resolve_xdsl_python; the case's
    XDSL_CCPP_PYTHON is <xdsl_python>) for xdsl_ccpp's and xdsl's paths
    and put them on sys.path.
    """
    try:
        #pylint: disable=import-outside-toplevel,unused-import
        import xdsl_ccpp  # noqa: F401
        #pylint: enable=import-outside-toplevel,unused-import
        return
    except ImportError:
        pass
    # end try
    xdsl_exe = _resolve_xdsl_python(os.path.join(bldroot, "ccpp"), xdsl_python)
    if xdsl_exe != sys.executable:
        # Use __path__[0] instead of __file__ because editable
        # installs expose xdsl_ccpp as a namespace package with
        # __file__ = None; __path__[0] is always the real dir.
        probe_script = (
            "import os, xdsl_ccpp, xdsl\n"
            "xc = list(xdsl_ccpp.__path__)[0]\n"
            "xx = list(xdsl.__path__)[0]\n"
            "print(os.path.dirname(xc))\n"
            "print(os.path.dirname(xx))\n"
        )
        probe_out = subprocess.check_output(
            [xdsl_exe, "-c", probe_script], text=True).strip().split("\n")
        for path in probe_out:
            if path and path not in sys.path:
                sys.path.insert(0, path)
            # end if
        # end for
    # end if

###############################################################################
def _xdsl_ccpp_py_api(bldroot, xdsl_python):
###############################################################################
    """
    xdsl_ccpp's public Python API (xdsl_ccpp.frontend.py_api), for the build
    steps that ask xdsl_ccpp in-process: scheme discovery
    (metadata_table_names) and the datatable report (datatable_report).
    """
    _make_xdsl_ccpp_importable(bldroot, xdsl_python)
    #pylint: disable=import-outside-toplevel
    from xdsl_ccpp.frontend import py_api
    #pylint: enable=import-outside-toplevel
    return py_api

###############################################################################
def _resolved_vars_adapter(cap_database, ccpp_generator, bldroot, xdsl_python):
###############################################################################
    """
    The backend-neutral ResolvedVar adapter (see resolved_var.py) that
    write_init_files() and write_restart_physics() consume:
    <cap_database> is capgen's CCPPDatabaseObj, or for <ccpp_generator>
    'xdsl_ccpp' the path of its resolved-variables JSON file.
    <xdsl_python> is the case's XDSL_CCPP_PYTHON (see _resolve_xdsl_python).
    """
    if ccpp_generator == "xdsl_ccpp":
        # Deferred import (see note at top of file); _REG_GEN_DIR was
        # removed from sys.path after this file's own imports, so it's
        # restored here just for this one.
        _make_xdsl_ccpp_importable(bldroot, xdsl_python)
        sys.path.append(_REG_GEN_DIR)
        #pylint: disable=import-outside-toplevel
        # Deliberately deferred (see comment above) -- not a style lapse.
        from resolved_var_xdsl_ccpp import XdslCcppResolvedVars
        #pylint: enable=import-outside-toplevel
        sys.path.remove(_REG_GEN_DIR)
        return XdslCcppResolvedVars(cap_database)
    # end if
    return _capgen_framework()[4].Capgenv1ResolvedVars(cap_database)

###############################################################################
def generate_init_routines(build_cache, bldroot, force_ccpp, force_init,
                           source_mods_dir, gen_fort_indent,
                           cap_database, ic_names, registry_constituents,
                           vars_init_value, ccpp_generator="capgen",
                           xdsl_python=""):
###############################################################################
    """
    Generate the host model initialization source code files
    (phys_vars_init_check.F90 and physics_inputs.F90) using
    both the registry and the CCPP physics suites if required
    (new case or changes to registry or CCPP source(s), meta-data,
    and/or script).

    <ccpp_generator> ('capgen' or 'xdsl_ccpp') selects which ResolvedVar
    adapter wraps <cap_database> (a CCPPDatabaseObj vs. a JSON path).
    <xdsl_python> is the case's XDSL_CCPP_PYTHON (see _resolve_xdsl_python).
    """

    # Add new directory to build path:
    init_dir = os.path.join(bldroot, "phys_init")
    # Use this for cache check
    gen_init_file = os.path.join(_REG_GEN_DIR, "write_init_files.py")

    # Figure out if we need to generate new initialization routines:
    if os.path.exists(init_dir):
        # Check if registry and / or CCPP suites were modified:
        if force_ccpp or force_init:
            do_gen_init = True
        else:
            # If not, then check cache to see if actual
            # "write_init_files.py" was modified:
            do_gen_init = build_cache.init_write_mismatch(gen_init_file)
    else:
        # If no directory exists, then one will need
        # to create new routines:
        os.mkdir(init_dir)
        do_gen_init = True
    # End if

    if do_gen_init:

        # Run initialization files generator:
        # Yes, we are passing a pointer to the find_file function for use
        #   within write_init_files (so that write_init_files can be the place
        #   where the source include files are stored).
        source_paths = [source_mods_dir, _REG_GEN_DIR]
        # write_init_files() consumes a backend-neutral ResolvedVar adapter
        # (see resolved_var.py), not a raw CCPPDatabaseObj.
        resolved_vars = _resolved_vars_adapter(cap_database, ccpp_generator,
                                               bldroot, xdsl_python)
        retmsg = write_init_files(resolved_vars, ic_names, registry_constituents, vars_init_value,
                                  init_dir, _find_file, source_paths,
                                  gen_fort_indent, _LOGGER)

        #Check that script ran properly:
        #-----
        if retmsg:
            emsg = "ERROR: Unable to generate CAM init source code, error message is:\n{}"
            raise CamAutoGenError(emsg.format(retmsg))
        #-----

        # save build details in the build cache
        build_cache.update_init_gen(gen_init_file)
    # End if

    return init_dir

###############################################################################
def generate_restart_routines(build_cache, bldroot, force_ccpp, force_restart,
                              gen_fort_indent, cap_database, registry_constituents,
                              restart_vars, ccpp_generator="capgen",
                              xdsl_python=""):
###############################################################################
    """
    Generate the physics restart routines (restart_physics.F90) using
    both the registry and the CCPP physics suites if required
    (new case or changes to registry or CCPP source(s), meta-data,
    and/or script).

    <ccpp_generator> and <xdsl_python> select the ResolvedVar adapter
    for <cap_database>, as in generate_init_routines.
    """

    #Add new directory to build path:
    restart_dir = os.path.join(bldroot, "phys_restart")
    # Use this for cache check
    gen_restart_file = os.path.join(_REG_GEN_DIR, "write_restart_physics.py")

    # Figure out if we need to generate new restart routines:
    if os.path.exists(restart_dir):
        # Check if registry and / or CCPP suites were modified:
        if force_ccpp or force_restart:
            do_gen_restart = True
        else:
            #If not, then check cache to see if actual
            #"restart_physics.py" was modified:
            do_gen_restart = build_cache.restart_write_mismatch(gen_restart_file)
    else:
        #If no directory exists, then one will need
        # to create new routines:
        os.mkdir(restart_dir)
        do_gen_restart = True
    # End if
    if do_gen_restart:
        resolved_vars = _resolved_vars_adapter(cap_database, ccpp_generator,
                                               bldroot, xdsl_python)
        retmsg = write_restart_physics(resolved_vars, registry_constituents, restart_vars,
                                       restart_dir, gen_fort_indent, _LOGGER)

        #Check that script ran properly
        if retmsg:
            emsg = f"ERROR: Unable to generate CAM restart source code, error message is:\n{retmsg}"
            raise CamAutoGenError(emsg)
        #-----

        # save build details in the build cache
        build_cache.update_restart_gen(gen_restart_file)

    return restart_dir

#############
# End of file
#############
