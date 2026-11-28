"""
Generic helpers for CAM-SIMA's code generators: XML reading and schema
validation, a Fortran source writer, logging setup, error classes and a parse
context for messages. Used by the registry, init and restart generators,
the namelist-reader generator, the history configuration and the build cache,
whichever CCPP generator (capgen or xdsl_ccpp) builds the caps.

Provenance: exact copies of five ccpp_framework modules at commit 32f54e6
(https://github.com/NCAR/ccpp-framework, scripts/), Apache License 2.0
(see ccpp_framework/LICENSE; CAM-SIMA is also Apache-2.0):

    fortran_write.py   scripts/fortran_tools/fortran_write.py
    xml_tools.py       scripts/parse_tools/xml_tools.py
    parse_source.py    scripts/parse_tools/parse_source.py
    parse_object.py    scripts/parse_tools/parse_object.py
    parse_log.py       scripts/parse_tools/parse_log.py

The only changes are the imports between them, which are relative here
(``from .parse_source import ...``); ``xml_tools.py`` also no longer puts its
own directory at the front of ``sys.path``. Both matter because capgen builds
still have ccpp_framework's modules of the same names on the path: plain-name
imports would let one shadow the other.

Why copies: an xdsl_ccpp build must use no part of ccpp_framework (xdsl-ccpp
BACKLOG ``capgen-free-build``, step A). Capgen builds use these copies too;
the code is the same, so their output is unchanged.

The names below are those ccpp_framework's ``parse_tools`` and
``fortran_tools`` packages export from these modules, so an import changes
only its module name.
"""

from .parse_source import ParseContext, ParseSource
from .parse_source import ParseSyntaxError, ParseInternalError
from .parse_source import CCPPError, context_string, type_name
from .parse_source import unique_standard_name, reset_standard_name_counter
from .parse_object import ParseObject
from .parse_log import init_log, set_log_level, flush_log
from .parse_log import set_log_to_stdout, set_log_to_null
from .parse_log import set_log_to_file, verbose
from .xml_tools import find_schema_file, find_schema_version
from .xml_tools import read_xml_file, validate_xml_file
from .xml_tools import expand_nested_suites, write_xml_file
from .fortran_write import FortranWriter

__all__ = [
    "ParseContext", "ParseSource", "ParseSyntaxError", "ParseInternalError",
    "CCPPError", "context_string", "type_name", "unique_standard_name",
    "reset_standard_name_counter", "ParseObject", "init_log", "set_log_level",
    "flush_log", "set_log_to_stdout", "set_log_to_null", "set_log_to_file",
    "verbose", "find_schema_file", "find_schema_version", "read_xml_file",
    "validate_xml_file", "expand_nested_suites", "write_xml_file",
    "FortranWriter",
]
