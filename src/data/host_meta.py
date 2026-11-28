#!/usr/bin/env python3

"""
Backend-neutral records for host metadata tables, as the registry generator
(generate_registry_data.py, metadata_file_to_files) uses them.

Two readers produce them: ccpp_framework's parse_metadata_file (capgen
builds, in generate_registry_data.py) and xdsl_ccpp's read_host_metadata
(xdsl_ccpp builds, host_meta_xdsl_ccpp.py). Both give the same records for
the same file, so the registry objects built from them are the same.
Like resolved_var.py, this module imports neither generator.
"""

from collections import namedtuple

# One [ccpp-table-properties] table: <name>, <type> ('host', 'module' or
# 'ddt'), the Fortran <module> it lives in, and its <variables> (MetaVar),
# CCPP loop variables and constants left out.
MetaTable = namedtuple('MetaTable', ['name', 'type', 'module', 'variables'])

# One variable of a table. <local_name>, <standard_name> and <dimensions>
# (a list of standard names, 'ccpp_constant_one:' ranges possible) are
# lowercase; <units>, <type> and <kind> (None if not given) are as written;
# <protected> is a bool.
MetaVar = namedtuple('MetaVar', ['local_name', 'standard_name', 'units',
                                 'type', 'kind', 'protected', 'dimensions'])
