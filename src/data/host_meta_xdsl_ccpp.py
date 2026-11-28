#!/usr/bin/env python3

"""
Adapter: read a host metadata file with xdsl_ccpp's read_host_metadata and
return host_meta.MetaTable records, for an xdsl_ccpp build's registry
generation (generate_registry_data.py, metadata_file_to_files).

xdsl_ccpp keeps names in the case they are written; CAM-SIMA's registry
uses lowercase names, as ccpp_framework's parser gives them, so this
adapter lowercases local names, standard names and dimensions. xdsl_ccpp is
imported only when a file is read, so importing this module needs no
xdsl_ccpp.
"""

from host_meta import MetaTable, MetaVar


def read_meta_tables(file_path):
    """Return the tables of the host metadata file <file_path> as a list of
    MetaTable. A malformed file raises xdsl_ccpp's CcppInputError (a
    ValueError) with the file and line in its message."""
    #pylint: disable=import-outside-toplevel
    from xdsl_ccpp.frontend.py_api import read_host_metadata
    #pylint: enable=import-outside-toplevel
    tables = []
    for table in read_host_metadata(file_path):
        variables = [MetaVar(local_name=var.local_name.lower(),
                             standard_name=var.standard_name.lower(),
                             units=var.units, type=var.type, kind=var.kind,
                             protected=var.protected,
                             dimensions=[dim.lower() for dim in var.dimensions])
                     for var in table.variables]
        tables.append(MetaTable(name=table.name, type=table.type,
                                module=table.module, variables=variables))
    # end for
    return tables
